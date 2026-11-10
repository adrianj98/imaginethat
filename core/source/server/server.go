// Package server is the source type for an imagethat-web server. Its root
// lists one folder per vault. A client-decrypt server sends only ciphertext,
// so each vault is storage for the vault layer and decrypts on this machine;
// a server-decrypt server is asked to unlock the vault and sends plaintext,
// which is held in memory only.
package server

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/url"
	"path"
	"strings"
	"sync"

	"github.com/adrianm/imagethat/core/cache"
	"github.com/adrianm/imagethat/core/remote"
	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// Type is the server source type.
type Type struct {
	// Ranges is the shared network cache. When set, a client-decrypt
	// server's ciphertext is read through it; the app sets it at start-up.
	Ranges *cache.Ranges
}

// Default is the registered server type.
var Default = &Type{}

func init() { source.Register(Default) }

func (*Type) Info() source.TypeInfo {
	return source.TypeInfo{ID: "server", Name: "Server", Icon: "server.rack", Section: source.SectionServers, Order: 2}
}

func (*Type) Fields() []source.Field {
	return []source.Field{
		{ID: "address", Label: "Address", Kind: source.FieldText, Required: true},
		{ID: "accessPassword", Label: "Access password", Kind: source.FieldPassword},
	}
}

// DisplayName is the server's host.
func (*Type) DisplayName(cfg source.Config) string {
	addr, ok := NormalizeAddress(cfg.Values["address"])
	if !ok {
		return cfg.Values["address"]
	}
	u, err := url.Parse(addr)
	if err != nil {
		return addr
	}
	return u.Hostname()
}

// Normalize writes the address in its full form.
func (*Type) Normalize(values map[string]string) map[string]string {
	out := make(map[string]string, len(values))
	for k, v := range values {
		out[k] = v
	}
	if addr, ok := NormalizeAddress(values["address"]); ok {
		out["address"] = addr
	}
	return out
}

// Connect checks the server answers and lists its vaults. A client-decrypt
// server needs its access password first; without one, or with a wrong one,
// the error is remote.ErrWrongAccessPassword.
func (t *Type) Connect(ctx context.Context, cfg source.Config, _ source.Host) (source.Source, error) {
	addr, ok := NormalizeAddress(cfg.Values["address"])
	if !ok {
		return nil, fmt.Errorf("%w: enter a server address like https://nas.local:8347", vault.ErrInvalidPath)
	}
	// No certificate pinning, as in the Mac app.
	client, err := remote.New(addr, remote.Options{})
	if err != nil {
		return nil, err
	}
	mode, err := client.Info(ctx)
	if err != nil {
		return nil, err
	}
	b := &base{client: client, addr: addr}
	if mode == remote.ModeClientDecrypt {
		access := cfg.Values["accessPassword"]
		if access == "" {
			return nil, remote.ErrWrongAccessPassword
		}
		if err := client.Login(ctx, access); err != nil {
			return nil, err
		}
	}
	if err := b.refresh(ctx); err != nil {
		return nil, err
	}
	if mode == remote.ModeClientDecrypt {
		return &clientDecrypt{base: b, ranges: t.Ranges}, nil
	}
	return &serverDecrypt{base: b}, nil
}

// NormalizeAddress accepts "nas.local:8347" as well as full URLs. Loopback
// defaults to http, anything else to https: the server refuses plain HTTP off
// loopback. It is AppState.normalizeServerURL.
func NormalizeAddress(input string) (string, bool) {
	text := strings.TrimSpace(input)
	if text == "" {
		return "", false
	}
	if !strings.Contains(text, "://") {
		host := text
		if parts := strings.FieldsFunc(text, func(r rune) bool { return r == ':' }); len(parts) > 0 {
			host = parts[0]
		}
		loopback := host == "localhost" || strings.HasPrefix(host, "127.") || strings.HasPrefix(text, "[::1]")
		if loopback {
			text = "http://" + text
		} else {
			text = "https://" + text
		}
	}
	text = strings.TrimRight(text, "/")
	u, err := url.Parse(text)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" {
		return "", false
	}
	return text, true
}

// passwordKey is RemoteLocation.passwordKey: the URL the Mac app saves a
// remote vault's password under. Swift's URLComponents leaves some characters
// unescaped that Go's would not, so the escaping is spelled out.
func passwordKey(server, vaultID string) string {
	const (
		pathOK  = "!$&'()*+,/:;=@"
		queryOK = "!$'()*+,/:;?@"
	)
	return "imagethat-server://vault/" + escape(vaultID, pathOK) + "?server=" + escape(server, queryOK)
}

func escape(s, allowed string) string {
	var b strings.Builder
	for _, c := range []byte(s) {
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9',
			c == '-', c == '.', c == '_', c == '~', strings.IndexByte(allowed, c) >= 0:
			b.WriteByte(c)
		default:
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return b.String()
}

// base is what both kinds of server share: the root, which lists the vaults.
type base struct {
	client *remote.Client
	addr   string

	mu     sync.Mutex
	vaults []remote.VaultInfo
}

func (b *base) refresh(ctx context.Context) error {
	vs, err := b.client.Vaults(ctx)
	if err != nil {
		return err
	}
	b.mu.Lock()
	b.vaults = vs
	b.mu.Unlock()
	return nil
}

// names gives each vault the name it is listed under: its own, or with its ID
// when another vault has the same name.
func names(vs []remote.VaultInfo) []string {
	count := map[string]int{}
	for _, v := range vs {
		count[v.Name]++
	}
	out := make([]string, len(vs))
	for i, v := range vs {
		out[i] = v.Name
		if count[v.Name] > 1 {
			out[i] = v.Name + " (" + v.ID + ")"
		}
	}
	return out
}

func (b *base) lookup(name string) (string, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for i, n := range names(b.vaults) {
		if n == name {
			return b.vaults[i].ID, true
		}
	}
	return "", false
}

// vaultID is the ID of the vault listed as name.
func (b *base) vaultID(ctx context.Context, name string) (string, error) {
	if id, ok := b.lookup(name); ok {
		return id, nil
	}
	if err := b.refresh(ctx); err != nil {
		return "", err
	}
	if id, ok := b.lookup(name); ok {
		return id, nil
	}
	return "", fmt.Errorf("%w: no vault %q on this server", fs.ErrNotExist, name)
}

func (b *base) List(ctx context.Context, p string) ([]source.Entry, error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return nil, err
	}
	if clean != "" {
		return nil, b.locked(ctx, clean)
	}
	if err := b.refresh(ctx); err != nil {
		return nil, err
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	out := make([]source.Entry, len(b.vaults))
	for i, n := range names(b.vaults) {
		out[i] = source.Entry{Name: n, Kind: source.KindDir, VaultRoot: true}
	}
	return out, nil
}

func (b *base) Open(ctx context.Context, p string) (xfer.Source, error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return nil, err
	}
	if clean == "" {
		return nil, fmt.Errorf("%w: the server is not a file", vault.ErrInvalidPath)
	}
	return nil, b.locked(ctx, clean)
}

// locked is the error for a path inside a vault that has not been unlocked,
// or the not-found one when the path names no vault.
func (b *base) locked(ctx context.Context, clean string) error {
	name, _, _ := strings.Cut(clean, "/")
	if _, err := b.vaultID(ctx, name); err != nil {
		return err
	}
	return fmt.Errorf("%w: unlock %q first", remote.ErrLocked, name)
}

func (b *base) Close() error { return nil }

// VaultKey is RemoteLocation.passwordKey for the vault listed as root, which
// is where the Mac app already saves its password.
func (b *base) VaultKey(root string) string {
	id, ok := b.lookup(root)
	if !ok {
		id = root
	}
	return passwordKey(b.addr, id)
}

// clientDecrypt is a server that sends ciphertext only.
type clientDecrypt struct {
	*base
	ranges *cache.Ranges
}

var (
	_ source.Namer        = (*Type)(nil)
	_ source.Normalizer   = (*Type)(nil)
	_ source.VaultStorage = (*clientDecrypt)(nil)
)

func (s *clientDecrypt) VaultFS(root string) (vault.VFS, error) {
	id, err := s.vaultID(context.Background(), root)
	if err != nil {
		return nil, err
	}
	return s.client.VaultFS(id, s.ranges), nil
}

// serverDecrypt is a server that unlocks vaults and sends plaintext. It has no
// ciphertext to give the vault layer, so it unlocks vaults itself.
type serverDecrypt struct {
	*base
}

var _ source.Unlocker = (*serverDecrypt)(nil)

func (s *serverDecrypt) Unlock(ctx context.Context, root, password string) (source.Source, error) {
	id, err := s.vaultID(ctx, root)
	if err != nil {
		return nil, err
	}
	pv, err := s.client.UnlockPlain(ctx, id, password)
	if err != nil {
		return nil, err
	}
	return &plainVault{pv: pv}, nil
}

// plainVault is a vault the server has unlocked, read and written through its
// API. Decrypted bytes pass through memory and nowhere else.
type plainVault struct {
	pv *remote.PlainVault
}

var (
	_ source.Writer  = (*plainVault)(nil)
	_ source.Aborter = (*plainWriter)(nil)
)

func (v *plainVault) List(_ context.Context, p string) ([]source.Entry, error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return nil, err
	}
	des, err := v.pv.ListDir(clean)
	if err != nil {
		return nil, v.notFoundOr(clean, err)
	}
	out := make([]source.Entry, 0, len(des))
	for _, de := range des {
		e := source.Entry{Name: de.Name}
		if de.IsDir {
			e.Kind = source.KindDir
		} else {
			e.Size = de.Size
			e.Kind, e.ContentType = source.Classify(de.Name)
		}
		out = append(out, e)
	}
	return out, nil
}

func (v *plainVault) Open(_ context.Context, p string) (xfer.Source, error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return nil, err
	}
	size, err := v.pv.FileSize(clean)
	if err != nil {
		return nil, v.notFoundOr(clean, err)
	}
	return &plainFile{pv: v.pv, path: clean, size: size}, nil
}

// notFoundOr turns a failure under a missing folder into a not-found error.
// The server answers 500 rather than 404 when a folder above the path's parent
// is missing, so after any other failure the folders above are listed, from
// the top, to see whether one is missing.
func (v *plainVault) notFoundOr(clean string, err error) error {
	if errors.Is(err, fs.ErrNotExist) || errors.Is(err, remote.ErrLocked) || errors.Is(err, remote.ErrWrongPassword) {
		return err
	}
	parts := strings.Split(clean, "/")
	for i := 1; i < len(parts); i++ {
		dir := strings.Join(parts[:i], "/")
		if _, perr := v.pv.ListDir(dir); errors.Is(perr, fs.ErrNotExist) {
			return fmt.Errorf("%w: %s", fs.ErrNotExist, dir)
		}
	}
	return err
}

func (v *plainVault) Close() error { return v.pv.Close() }

type plainFile struct {
	pv   *remote.PlainVault
	path string
	size int64
}

func (f *plainFile) ReadAt(b []byte, off int64) (int, error) { return f.pv.ReadAt(f.path, off, b) }
func (f *plainFile) Size() int64                             { return f.size }
func (f *plainFile) Close() error                            { return nil }

func (v *plainVault) Mkdir(_ context.Context, p string) error {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return err
	}
	return v.pv.Mkdir(clean)
}

func (v *plainVault) Delete(_ context.Context, p string) error {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return err
	}
	if clean == "" {
		return fmt.Errorf("%w: cannot delete the root", vault.ErrInvalidPath)
	}
	return v.pv.Remove(clean)
}

func (v *plainVault) Rename(_ context.Context, from, to string) error {
	f, err := vault.CleanPath(from)
	if err != nil {
		return err
	}
	t, err := vault.CleanPath(to)
	if err != nil {
		return err
	}
	return v.pv.Move(f, t)
}

// Create makes the file's missing parent folders. The bytes stream to a hidden
// file beside it, which replaces the old file on Close, so a partly written
// file is never listed and the old content stays until then.
func (v *plainVault) Create(ctx context.Context, p string) (io.WriteCloser, error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return nil, err
	}
	if clean == "" {
		return nil, fmt.Errorf("%w: no file name", vault.ErrInvalidPath)
	}
	dir := path.Dir(clean)
	if dir == "." {
		dir = ""
	}
	// Listing the root finds out whether the vault is still unlocked, which
	// the streamed upload cannot do for itself. The server cannot be asked
	// whether a deep folder exists (it answers 500 when one above its parent
	// is missing), so the folders are always walked; making one that exists is
	// a conflict, which is fine.
	if _, err := v.pv.ListDir(""); err != nil {
		return nil, err
	}
	if dir != "" {
		if err := v.mkdirAll(dir); err != nil {
			return nil, err
		}
	}
	up, tmp, err := v.pv.CreateTemp(dir)
	if err != nil {
		return nil, err
	}
	// Ending the body unblocks a Write stuck behind a slow server.
	context.AfterFunc(ctx, func() { up.Close() })
	return &plainWriter{ctx: ctx, pv: v.pv, up: up, tmp: tmp, dest: clean}, nil
}

func (v *plainVault) mkdirAll(dir string) error {
	cur := ""
	for _, part := range strings.Split(dir, "/") {
		cur = path.Join(cur, part)
		if err := v.pv.Mkdir(cur); err != nil && !errors.Is(err, fs.ErrExist) {
			return err
		}
	}
	return nil
}

type plainWriter struct {
	ctx  context.Context
	pv   *remote.PlainVault
	up   io.WriteCloser
	tmp  string
	dest string

	once sync.Once
	err  error // the result of whichever of Close or Abort ran first
}

func (w *plainWriter) Write(b []byte) (int, error) { return w.up.Write(b) }

// Close finishes the upload, then puts the file in place of any old one.
func (w *plainWriter) Close() error {
	w.once.Do(func() {
		w.err = w.up.Close()
		if w.err == nil {
			w.err = w.ctx.Err() // the body was ended early: the file is partial
		}
		if w.err != nil {
			_ = w.pv.Remove(w.tmp)
			return
		}
		w.err = w.replace()
	})
	return w.err
}

// replace moves the old file aside, moves the new one in, and deletes the old
// one. The server cannot overwrite, and at every step one complete copy
// survives: if the move fails the old file is put back; if even that fails,
// both stay on the server under their hidden names.
func (w *plainWriter) replace() error {
	dir, name := path.Split(w.dest)
	des, err := w.pv.ListDir(strings.TrimSuffix(dir, "/"))
	if err != nil {
		_ = w.pv.Remove(w.tmp)
		return err
	}
	exists := false
	for _, de := range des {
		if de.Name != name {
			continue
		}
		if de.IsDir {
			_ = w.pv.Remove(w.tmp)
			return fmt.Errorf("%w: %q is a folder", fs.ErrExist, w.dest)
		}
		exists = true
	}
	if !exists {
		if err := w.pv.Move(w.tmp, w.dest); err != nil {
			_ = w.pv.Remove(w.tmp)
			return err
		}
		return nil
	}
	aside := w.tmp + ".old"
	if err := w.pv.Move(w.dest, aside); err != nil {
		_ = w.pv.Remove(w.tmp)
		return err
	}
	if err := w.pv.Move(w.tmp, w.dest); err != nil {
		if rerr := w.pv.Move(aside, w.dest); rerr != nil {
			return fmt.Errorf("%w (the old file is kept as %s and the new one as %s)", err, aside, w.tmp)
		}
		_ = w.pv.Remove(w.tmp)
		return err
	}
	_ = w.pv.Remove(aside) // the new file is in place; a leftover hidden copy is harmless
	return nil
}

// Abort drops the upload; nothing appears under the final name and an
// existing file is left as it was. The upload is finished, not cut off, before
// the hidden file is deleted: a server cannot tell a cut-off body from a
// complete one, and could otherwise finish it after the delete. It reports a
// failure to delete the hidden file, which would stay on the server.
func (w *plainWriter) Abort() error {
	w.once.Do(func() {
		_ = w.up.Close()
		// Not found is expected when the server refused the upload.
		if err := w.pv.Remove(w.tmp); err != nil && !errors.Is(err, fs.ErrNotExist) {
			w.err = err
		}
	})
	return w.err
}
