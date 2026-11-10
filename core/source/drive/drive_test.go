package drive

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"testing"

	"github.com/adrianm/imagethat/core/cache"
	gdrive "github.com/adrianm/imagethat/core/drive"
	"github.com/adrianm/imagethat/core/drive/drivetest"
	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/source/sourcetest"
	"github.com/adrianm/imagethat/core/xfer"
)

// host is a fake source.Host. When signIn is set, OpenURL plays the browser:
// it follows the sign-in redirect with a good code.
type host struct {
	mu      sync.Mutex
	secrets map[string]string
	opened  []string
	signIn  bool
}

func newHost() *host { return &host{secrets: map[string]string{}} }

func (h *host) SecretGet(k string) (string, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.secrets[k], nil
}

func (h *host) SecretSet(k, v string) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.secrets[k] = v
	return nil
}

func (h *host) SecretDelete(k string) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	delete(h.secrets, k)
	return nil
}

func (h *host) OpenURL(u string) {
	h.mu.Lock()
	h.opened = append(h.opened, u)
	h.mu.Unlock()
	if !h.signIn {
		return
	}
	q, err := url.Parse(u)
	if err != nil {
		panic(err)
	}
	redirect := q.Query().Get("redirect_uri") + "?" + url.Values{
		"code": {"good-code"}, "state": {q.Query().Get("state")},
	}.Encode()
	go func() {
		if resp, err := http.Get(redirect); err == nil {
			resp.Body.Close()
		}
	}()
}

func (h *host) openedCount() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.opened)
}

// typeFor is a Type whose client talks to the fake server.
func typeFor(srv *drivetest.Server) *Type {
	return &Type{Endpoints: func(c *gdrive.Config) {
		c.APIBase, c.TokenURL, c.AuthURL = srv.URL, srv.URL+"/token", srv.URL+"/auth"
	}}
}

var values = map[string]string{"clientID": "client", "clientSecret": "secret"}

// connect returns a source for srv that is already signed in.
func connect(t *testing.T, srv *drivetest.Server) *Source {
	t.Helper()
	h := newHost()
	h.secrets[RefreshTokenKey] = srv.Config().RefreshToken
	src, err := typeFor(srv).Connect(context.Background(), source.Config{ID: "gd", Values: values}, h)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { src.Close() })
	return src.(*Source)
}

func TestContract(t *testing.T) {
	sourcetest.Run(t, func(t *testing.T) source.Source {
		srv := drivetest.New()
		t.Cleanup(srv.Close)
		return connect(t, srv)
	})
}

func TestCanCacheNeedsTheStore(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	src := connect(t, srv)
	if src.CanCache() {
		t.Error("no store set, so nothing can be kept")
	}
	ranges, err := cache.SharedRanges(t.TempDir(), 0)
	if err != nil {
		t.Fatal(err)
	}
	src.ranges = ranges
	if !src.CanCache() {
		t.Error("with a store it should be able to cache")
	}
}

func TestTypeInfo(t *testing.T) {
	typ, ok := source.Lookup("googleDrive")
	if !ok {
		t.Fatal("googleDrive is not registered")
	}
	info := typ.Info()
	if info.Section != source.SectionGoogleDrive || !info.SingleInstance {
		t.Errorf("Info = %+v", info)
	}
	fields := typ.Fields()
	want := []struct {
		id   string
		kind source.FieldKind
	}{{"clientID", source.FieldText}, {"clientSecret", source.FieldPassword}, {"signin", source.FieldSignIn}}
	if len(fields) != len(want) {
		t.Fatalf("Fields = %+v", fields)
	}
	for i, w := range want {
		if fields[i].ID != w.id || fields[i].Kind != w.kind {
			t.Errorf("field %d = %+v, want %v", i, fields[i], w)
		}
	}
}

func TestSignInStoresToken(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	h := newHost()
	h.signIn = true
	src, err := typeFor(srv).Connect(context.Background(), source.Config{ID: "gd", Values: values}, h)
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	if h.openedCount() != 1 {
		t.Errorf("OpenURL called %d times, want 1", h.openedCount())
	}
	if got, _ := h.SecretGet("googleDrive/refreshToken"); got != srv.Config().RefreshToken {
		t.Errorf("stored token = %q, want %q", got, srv.Config().RefreshToken)
	}
	if _, err := src.List(context.Background(), ""); err != nil {
		t.Errorf("List after sign-in: %v", err)
	}
}

func TestReconnectUsesSavedToken(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	h := newHost()
	h.secrets[RefreshTokenKey] = srv.Config().RefreshToken
	src, err := typeFor(srv).Connect(context.Background(), source.Config{ID: "gd", Values: values}, h)
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	if h.openedCount() != 0 {
		t.Errorf("OpenURL called %d times with a saved token", h.openedCount())
	}
	if _, err := src.List(context.Background(), ""); err != nil {
		t.Errorf("List: %v", err)
	}
}

func TestDuplicateNamesResolveStably(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	first := srv.AddFile("root", "a.jpg", "image/jpeg", []byte("first"))
	second := srv.AddFile("root", "a.jpg", "image/jpeg", []byte("second!"))
	src := connect(t, srv)
	ctx := context.Background()

	names := func() []string {
		entries, err := src.List(ctx, "")
		if err != nil {
			t.Fatal(err)
		}
		var out []string
		for _, e := range entries {
			out = append(out, e.Name)
		}
		return out
	}
	got := names()
	want := []string{"a.jpg", "a.jpg (" + second + ")"}
	if len(got) != 2 || got[0] != want[0] || got[1] != want[1] {
		t.Fatalf("names = %q, want %q", got, want)
	}
	if again := names(); again[0] != got[0] || again[1] != got[1] {
		t.Errorf("names changed between listings: %q then %q", got, again)
	}
	for name, content := range map[string]string{want[0]: "first", want[1]: "second!"} {
		f, err := src.Open(ctx, name)
		if err != nil {
			t.Fatalf("Open(%q): %v", name, err)
		}
		buf := make([]byte, f.Size())
		if _, err := f.ReadAt(buf, 0); err != nil && !errors.Is(err, io.EOF) {
			t.Fatal(err)
		}
		f.Close()
		if string(buf) != content {
			t.Errorf("%q has %q, want %q", name, buf, content)
		}
	}
	_ = first
}

func TestEntryKindAndContentType(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	srv.AddFile("root", "clip.mov", "video/quicktime", []byte("x"))
	srv.AddFolder("root", "sub")
	src := connect(t, srv)
	entries, err := src.List(context.Background(), "")
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]source.Entry{}
	for _, e := range entries {
		got[e.Name] = e
	}
	if e := got["clip.mov"]; e.Kind != source.KindVideo || e.ContentType != "video/quicktime" || e.ModTime.IsZero() {
		t.Errorf("clip.mov = %+v", e)
	}
	if e := got["sub"]; e.Kind != source.KindDir || e.ContentType != "" {
		t.Errorf("sub = %+v", e)
	}
}

func TestCreateOverwritesAndAbortKeepsOriginal(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	id := srv.AddFile("root", "a.jpg", "image/jpeg", []byte("old"))
	src := connect(t, srv)
	ctx := context.Background()

	w, err := src.Create(ctx, "a.jpg")
	if err != nil {
		t.Fatal(err)
	}
	w.Write([]byte("new content"))
	if string(srv.Content(id)) != "old" {
		t.Error("old content replaced before Close")
	}
	a := w.(source.Aborter)
	if err := a.Abort(); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Errorf("Close after Abort = %v, want the first result (nil)", err)
	}
	if string(srv.Content(id)) != "old" {
		t.Errorf("after Abort content = %q, want old", srv.Content(id))
	}

	sourcetest.Seed(t, src, "a.jpg", []byte("new content"))
	if string(srv.Content(id)) != "new content" {
		t.Errorf("after overwrite content = %q", srv.Content(id))
	}
	if kids := srv.Children("root"); len(kids) != 1 {
		t.Errorf("root has %q, want only a.jpg", kids)
	}
}

func TestCreateMakesParents(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	src := connect(t, srv)
	sourcetest.Seed(t, src, "x/y/z.jpg", []byte("deep"))
	x := srv.Lookup("root", "x")
	y := srv.Lookup(x, "y")
	if srv.Lookup(y, "z.jpg") == "" {
		t.Errorf("x/y/z.jpg not created; root has %q", srv.Children("root"))
	}
}

func TestWriterRepeatCallsAreSafe(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	src := connect(t, srv)
	w, err := src.Create(context.Background(), "a.jpg")
	if err != nil {
		t.Fatal(err)
	}
	w.Write([]byte("x"))
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Errorf("second Close = %v", err)
	}
	if err := w.(source.Aborter).Abort(); err != nil {
		t.Errorf("Abort after Close = %v", err)
	}
	if srv.Lookup("root", "a.jpg") == "" {
		t.Error("file missing after Close then Abort")
	}
}

func TestRenameOntoExistingFails(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	srv.AddFile("root", "a.jpg", "image/jpeg", []byte("a"))
	srv.AddFile("root", "b.jpg", "image/jpeg", []byte("b"))
	src := connect(t, srv)
	err := src.Rename(context.Background(), "a.jpg", "b.jpg")
	if errcode.Code(err) != errcode.Exists {
		t.Errorf("Rename onto existing: %v, want exists", err)
	}
}

func TestOpenFolderIsInvalid(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	srv.AddFolder("root", "sub")
	src := connect(t, srv)
	if _, err := src.Open(context.Background(), "sub"); errcode.Code(err) != errcode.InvalidPath {
		t.Errorf("Open of a folder: %v, want invalid_path", err)
	}
	if _, err := src.List(context.Background(), "../x"); errcode.Code(err) != errcode.InvalidPath {
		t.Errorf("List of ../x: %v, want invalid_path", err)
	}
}

func TestVaultOnDrive(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	folder := srv.AddFolder("root", "vault")
	if err := gdrive.InitVault(srv.Client(), folder, "pw"); err != nil {
		t.Fatal(err)
	}
	src := connect(t, srv)
	ctx := context.Background()

	entries := source.MarkVaultRoots(ctx, src, "", mustList(t, src, ""))
	if len(entries) != 1 || !entries[0].VaultRoot {
		t.Fatalf("root entries = %+v, want the vault flagged", entries)
	}
	v, err := source.Unlock(ctx, src, "vault", "pw")
	if err != nil {
		t.Fatal(err)
	}
	defer v.Close()
	if !v.(source.CacheSupport).CanCache() {
		t.Error("a vault on Drive should be able to cache")
	}
	sourcetest.Seed(t, v, "album/photo.jpg", []byte("secret pixels"))

	list := mustList(t, v, "album")
	if len(list) != 1 || list[0].Name != "photo.jpg" || list[0].Kind != source.KindImage || list[0].Size != 13 {
		t.Fatalf("vault listing = %+v", list)
	}
	f, err := v.Open(ctx, "album/photo.jpg")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	buf := make([]byte, f.Size())
	if _, err := f.ReadAt(buf, 0); err != nil && !errors.Is(err, io.EOF) {
		t.Fatal(err)
	}
	if !bytes.Equal(buf, []byte("secret pixels")) {
		t.Errorf("read %q", buf)
	}
	for _, name := range srv.Children(folder) {
		if bytes.Contains([]byte(name), []byte("photo")) || bytes.Contains([]byte(name), []byte("album")) {
			t.Errorf("plaintext name %q reached Drive", name)
		}
	}
	if _, err := source.Unlock(ctx, src, "vault", "wrong"); errcode.Code(err) != errcode.WrongPassword {
		t.Errorf("wrong password: %v", err)
	}
}

func mustList(t *testing.T, s source.Source, p string) []source.Entry {
	t.Helper()
	entries, err := s.List(context.Background(), p)
	if err != nil {
		t.Fatal(err)
	}
	return entries
}

// The old app saves a Drive vault's password under "gdrive://<folder ID>"
// (unlockDriveVault in AppState.swift). Saved passwords must keep working.
func TestVaultKeyMatchesOldApp(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	id := srv.AddFolder("root", "vault")
	nested := srv.AddFolder(id, "inner")
	src := connect(t, srv)
	vs := source.VaultStorage(src)
	if got, want := vs.VaultKey("vault"), "gdrive://"+id; got != want {
		t.Errorf("VaultKey(vault) = %q, want %q", got, want)
	}
	if got, want := vs.VaultKey("vault/inner"), "gdrive://"+nested; got != want {
		t.Errorf("VaultKey(vault/inner) = %q, want %q", got, want)
	}
	if got := vs.VaultKey(""); got != "gdrive://root" {
		t.Errorf("VaultKey(root) = %q, want gdrive://root", got)
	}
	if got := vs.VaultKey("missing"); got != "" {
		t.Errorf("VaultKey(missing) = %q, want empty", got)
	}
}

func TestThumbnail(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	srv.AddFile("root", "a.jpg", "image/jpeg", []byte("x"))
	srv.AddFile("root", "n.txt", "text/plain", []byte("x"))
	src := connect(t, srv)
	b, err := src.Thumbnail(context.Background(), "a.jpg", 400)
	if err != nil || len(b) == 0 {
		t.Errorf("Thumbnail = %q, %v", b, err)
	}
	if _, err := src.Thumbnail(context.Background(), "n.txt", 400); errcode.Code(err) != errcode.NotFound {
		t.Errorf("Thumbnail of a text file: %v, want not_found", err)
	}
}

func TestCacheAndPrefetch(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	data := bytes.Repeat([]byte("0123456789"), 100)
	srv.AddFile("root", "a.jpg", "image/jpeg", data)
	ranges, err := cache.NewRanges(t.TempDir(), 0)
	if err != nil {
		t.Fatal(err)
	}
	typ := typeFor(srv)
	typ.Ranges = ranges
	h := newHost()
	h.secrets[RefreshTokenKey] = srv.Config().RefreshToken
	s, err := typ.Connect(context.Background(), source.Config{ID: "gd", Values: values}, h)
	if err != nil {
		t.Fatal(err)
	}
	c := s.(source.Cacher)
	ctx := context.Background()

	if c.IsCached("a.jpg") {
		t.Error("cached before Cache")
	}
	if err := c.Prefetch(ctx, "a.jpg", 10, 10); err != nil {
		t.Fatal(err)
	}
	if err := c.Cache(ctx, "a.jpg", xfer.Options{}); err != nil {
		t.Fatal(err)
	}
	if !c.IsCached("a.jpg") {
		t.Error("not cached after Cache")
	}
	before := srv.MediaRequests.Load()
	f, _ := s.Open(ctx, "a.jpg")
	buf := make([]byte, 20)
	if _, err := f.ReadAt(buf, 500); err != nil || !bytes.Equal(buf, data[500:520]) {
		t.Errorf("cached read = %q, %v", buf, err)
	}
	f.Close()
	if srv.MediaRequests.Load() != before {
		t.Error("a cached read went to Drive")
	}
	if fr := c.CachedFractions("a.jpg"); len(fr) != 1 || fr[0] != [2]float64{0, 1} {
		t.Errorf("CachedFractions = %v", fr)
	}
	if err := c.Uncache("a.jpg"); err != nil || c.IsCached("a.jpg") {
		t.Errorf("Uncache: err=%v cached=%v", err, c.IsCached("a.jpg"))
	}
}

// failThumbs refuses the first thumbnail fetch, as Drive does for an expired link.
type failThumbs struct {
	mu    sync.Mutex
	fails int
	tried int
}

func (f *failThumbs) RoundTrip(r *http.Request) (*http.Response, error) {
	if strings.HasPrefix(r.URL.Path, "/thumb/") {
		f.mu.Lock()
		f.tried++
		fail := f.fails > 0
		if fail {
			f.fails--
		}
		f.mu.Unlock()
		if fail {
			return &http.Response{StatusCode: http.StatusForbidden, Status: "403 Forbidden", Header: http.Header{},
				Body: io.NopCloser(strings.NewReader(`{"error":{"code":403,"message":"expired"}}`)), Request: r}, nil
		}
	}
	return http.DefaultTransport.RoundTrip(r)
}

func TestThumbnailRetriesAfterExpiredLink(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	srv.AddFile("root", "a.jpg", "image/jpeg", []byte("x"))
	ft := &failThumbs{fails: 1}
	typ := typeFor(srv)
	base := typ.Endpoints
	typ.Endpoints = func(c *gdrive.Config) { base(c); c.HTTPClient = &http.Client{Transport: ft} }
	h := newHost()
	h.secrets[RefreshTokenKey] = srv.Config().RefreshToken
	src, err := typ.Connect(context.Background(), source.Config{ID: "gd", Values: values}, h)
	if err != nil {
		t.Fatal(err)
	}
	b, err := src.(source.Thumbnailer).Thumbnail(context.Background(), "a.jpg", 400)
	if err != nil || len(b) == 0 {
		t.Fatalf("Thumbnail = %q, %v", b, err)
	}
	if ft.tried != 2 {
		t.Errorf("thumbnail fetched %d times, want 2 (refused, then retried)", ft.tried)
	}
}

func TestOpenSeesChangeMadeElsewhere(t *testing.T) {
	srv := drivetest.New()
	defer srv.Close()
	id := srv.AddFile("root", "a.jpg", "image/jpeg", []byte("short"))
	src := connect(t, srv)
	ctx := context.Background()
	mustList(t, src, "")
	srv.SetContent(id, []byte("a much longer replacement"))

	f, err := src.Open(ctx, "a.jpg")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if f.Size() != 25 {
		t.Fatalf("Size = %d, want 25", f.Size())
	}
	buf := make([]byte, 25)
	if n, err := f.ReadAt(buf, 0); n != 25 || (err != nil && !errors.Is(err, io.EOF)) || string(buf) != "a much longer replacement" {
		t.Errorf("read %q, %v", buf[:n], err)
	}
}

// A refresh token that stopped working must not survive Remove, or adding the
// source again would reuse it and never sign in.
func TestForgetDeletesTheRefreshToken(t *testing.T) {
	h := newHost()
	h.secrets[RefreshTokenKey] = "stale"
	var typ source.Type = &Type{}
	f, ok := typ.(source.Forgetter)
	if !ok {
		t.Fatal("the Drive type does not forget its token")
	}
	if err := f.Forget(h); err != nil {
		t.Fatal(err)
	}
	if _, kept := h.secrets[RefreshTokenKey]; kept {
		t.Error("the refresh token is still saved")
	}
}
