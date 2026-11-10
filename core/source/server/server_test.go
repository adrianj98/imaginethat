package server

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/source/sourcetest"
	"github.com/adrianm/imagethat/core/vault"
)

const (
	vaultPassword  = "vault-pw"
	accessPassword = "access-pw"
	vaultID        = "v1"
	vaultName      = "Holiday"
)

func writeJSON(w http.ResponseWriter, v any) { json.NewEncoder(w).Encode(v) }

// newVaultDir makes an empty gocryptfs vault.
func newVaultDir(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	if err := vault.Init(vault.NewLocalFS(dir), vaultPassword); err != nil {
		t.Fatal(err)
	}
	return dir
}

// clientFake is a client-decrypt imagethat-web server: it serves the vault
// directory's ciphertext and never sees a vault password.
type clientFake struct {
	dir     string
	logins  atomic.Int64
	allReqs atomic.Int64
}

func (f *clientFake) loggedIn(r *http.Request) bool {
	c, err := r.Cookie("sid")
	return err == nil && c.Value == "ok"
}

func (f *clientFake) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.allReqs.Add(1)
	p := r.URL.Query().Get("path")
	full := filepath.Join(f.dir, filepath.FromSlash(p))
	switch {
	case r.URL.Path == "/api/info":
		writeJSON(w, map[string]string{"mode": "client-decrypt"})
	case r.URL.Path == "/api/login":
		f.logins.Add(1)
		var body struct{ Password string }
		json.NewDecoder(r.Body).Decode(&body)
		if body.Password != accessPassword {
			http.Error(w, "no", http.StatusUnauthorized)
			return
		}
		http.SetCookie(w, &http.Cookie{Name: "sid", Value: "ok", Path: "/"})
	case !f.loggedIn(r):
		http.Error(w, "login required", http.StatusUnauthorized)
	case r.URL.Path == "/api/vaults":
		writeJSON(w, map[string]any{"vaults": []map[string]string{{"id": vaultID, "name": vaultName}}})
	case strings.HasSuffix(r.URL.Path, "/raw/list"):
		des, err := os.ReadDir(full)
		if err != nil {
			http.NotFound(w, r)
			return
		}
		type entry struct {
			Name  string `json:"name"`
			IsDir bool   `json:"isDir"`
			Size  int64  `json:"size"`
		}
		var out []entry
		for _, de := range des {
			info, _ := de.Info()
			out = append(out, entry{de.Name(), de.IsDir(), info.Size()})
		}
		writeJSON(w, map[string]any{"entries": out})
	case strings.HasSuffix(r.URL.Path, "/raw/file") && r.Method == http.MethodPut:
		tmp, err := os.CreateTemp(f.dir, ".put-")
		if err != nil {
			http.Error(w, err.Error(), 500)
			return
		}
		_, err = io.Copy(tmp, r.Body)
		tmp.Close()
		if err == nil {
			err = os.Rename(tmp.Name(), full)
		}
		if err != nil {
			os.Remove(tmp.Name())
			http.Error(w, err.Error(), 500)
		}
	case strings.HasSuffix(r.URL.Path, "/raw/file"):
		file, err := os.Open(full)
		if err != nil {
			http.NotFound(w, r)
			return
		}
		defer file.Close()
		http.ServeContent(w, r, "", time.Time{}, file)
	case strings.HasSuffix(r.URL.Path, "/raw/entry") && r.Method == http.MethodHead:
		if _, err := os.Stat(full); err != nil {
			http.NotFound(w, r)
		}
	case strings.HasSuffix(r.URL.Path, "/raw/entry") && r.Method == http.MethodDelete:
		var err error
		if r.URL.Query().Get("recursive") != "" {
			err = os.RemoveAll(full)
		} else {
			err = os.Remove(full)
		}
		if os.IsNotExist(err) {
			http.NotFound(w, r)
		} else if err != nil {
			http.Error(w, err.Error(), 500)
		}
	case strings.HasSuffix(r.URL.Path, "/raw/mkdir"):
		if err := os.Mkdir(full, 0o755); os.IsExist(err) {
			http.Error(w, "exists", http.StatusConflict)
		} else if err != nil {
			http.Error(w, err.Error(), 500)
		}
	case strings.HasSuffix(r.URL.Path, "/raw/rename"):
		var body struct{ From, To string }
		json.NewDecoder(r.Body).Decode(&body)
		if err := os.Rename(filepath.Join(f.dir, body.From), filepath.Join(f.dir, body.To)); err != nil {
			http.Error(w, err.Error(), 500)
		}
	default:
		http.NotFound(w, r)
	}
}

// plainFake is a server-decrypt imagethat-web server holding one vault. lock
// plays its idle timeout.
type plainFake struct {
	sess     *vault.Session
	unlocked atomic.Bool
	unlocks  atomic.Int64
	// failMove refuses moving a hidden upload into place; failDelete
	// refuses deleting one.
	failMove, failDelete atomic.Bool
}

func newPlainFake(t *testing.T) (*plainFake, string) {
	t.Helper()
	dir := newVaultDir(t)
	sess, err := vault.OpenLocal(dir, vaultPassword)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { sess.Close() })
	return &plainFake{sess: sess}, dir
}

func vaultErr(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, vault.ErrNotFound):
		http.Error(w, "not found", http.StatusNotFound)
	case errors.Is(err, vault.ErrExists):
		http.Error(w, "exists", http.StatusConflict)
	default:
		// Like the real server, a path under a missing folder gets here as 500.
		http.Error(w, err.Error(), http.StatusInternalServerError)
	}
}

func (f *plainFake) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	p := q.Get("path")
	op := path.Base(r.URL.Path)
	switch {
	case r.URL.Path == "/api/info":
		writeJSON(w, map[string]string{"mode": "server-decrypt"})
	case r.URL.Path == "/api/vaults":
		writeJSON(w, map[string]any{"vaults": []map[string]any{{"id": vaultID, "name": vaultName, "unlocked": f.unlocked.Load()}}})
	case op == "unlock":
		var body struct{ Password string }
		json.NewDecoder(r.Body).Decode(&body)
		if body.Password != vaultPassword {
			http.Error(w, "wrong password", http.StatusUnauthorized)
			return
		}
		f.unlocks.Add(1)
		f.unlocked.Store(true)
	case op == "lock":
		f.unlocked.Store(false)
	case !f.unlocked.Load():
		http.Error(w, "vault is locked", http.StatusUnauthorized)
	case op == "list":
		es, err := f.sess.ListDir(p)
		if err != nil {
			vaultErr(w, err)
			return
		}
		writeJSON(w, map[string]any{"path": p, "entries": es})
	case op == "file":
		file, err := f.sess.Open(p)
		if err != nil {
			vaultErr(w, err)
			return
		}
		defer file.Close()
		http.ServeContent(w, r, path.Base(p), time.Time{}, file)
	case op == "upload":
		if _, err := f.sess.Create(path.Join(p, q.Get("name")), r.Body); err != nil {
			vaultErr(w, err)
		}
	case op == "mkdir":
		var body struct{ Path string }
		json.NewDecoder(r.Body).Decode(&body)
		if err := f.sess.Mkdir(body.Path); err != nil {
			vaultErr(w, err)
		}
	case op == "move":
		var body struct{ From, To string }
		json.NewDecoder(r.Body).Decode(&body)
		if f.failMove.Load() && strings.Contains(body.From, ".imagethat-upload-") && !strings.HasSuffix(body.From, ".old") {
			http.Error(w, "move failed", http.StatusInternalServerError)
			return
		}
		if err := f.sess.Move(body.From, body.To); err != nil {
			vaultErr(w, err)
		}
	case op == "entry":
		if f.failDelete.Load() && strings.Contains(p, ".imagethat-upload-") {
			http.Error(w, "delete failed", http.StatusInternalServerError)
			return
		}
		if err := f.sess.Remove(p); err != nil {
			vaultErr(w, err)
		}
	default:
		http.NotFound(w, r)
	}
}

func serve(t *testing.T, h http.Handler) string {
	t.Helper()
	ts := httptest.NewServer(h)
	t.Cleanup(ts.Close)
	return ts.URL
}

func connect(t *testing.T, addr string, access string) (source.Source, error) {
	t.Helper()
	cfg := source.Config{ID: "s", Values: map[string]string{"address": addr, "accessPassword": access}}
	return (&Type{}).Connect(context.Background(), cfg, nil)
}

func mustConnect(t *testing.T, addr, access string) source.Source {
	t.Helper()
	src, err := connect(t, addr, access)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { src.Close() })
	return src
}

func unlock(t *testing.T, srv source.Source) source.Source {
	t.Helper()
	v, err := source.Unlock(context.Background(), srv, vaultName, vaultPassword)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { v.Close() })
	return v
}

func TestClientDecryptContract(t *testing.T) {
	sourcetest.Run(t, func(t *testing.T) source.Source {
		addr := serve(t, &clientFake{dir: newVaultDir(t)})
		return unlock(t, mustConnect(t, addr, accessPassword))
	})
}

func TestServerDecryptContract(t *testing.T) {
	sourcetest.Run(t, func(t *testing.T) source.Source {
		f, _ := newPlainFake(t)
		return unlock(t, mustConnect(t, serve(t, f), ""))
	})
}

func TestRegisteredFields(t *testing.T) {
	typ, ok := source.Lookup("server")
	if !ok {
		t.Fatal("server type is not registered")
	}
	info := typ.Info()
	if info.Section != source.SectionServers || info.SingleInstance {
		t.Errorf("info = %+v", info)
	}
	fields := typ.Fields()
	if len(fields) != 2 ||
		fields[0].ID != "address" || fields[0].Kind != source.FieldText || !fields[0].Required ||
		fields[1].ID != "accessPassword" || fields[1].Kind != source.FieldPassword || fields[1].Required {
		t.Errorf("fields = %+v", fields)
	}
}

func TestRootListsVaults(t *testing.T) {
	f, _ := newPlainFake(t)
	for name, srv := range map[string]source.Source{
		"client-decrypt": mustConnect(t, serve(t, &clientFake{dir: newVaultDir(t)}), accessPassword),
		"server-decrypt": mustConnect(t, serve(t, f), ""),
	} {
		entries, err := srv.List(context.Background(), "")
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if len(entries) != 1 || entries[0].Name != vaultName || entries[0].Kind != source.KindDir || !entries[0].VaultRoot {
			t.Errorf("%s: root = %+v", name, entries)
		}
		if _, err := srv.List(context.Background(), "nope"); errcode.Code(err) != errcode.NotFound {
			t.Errorf("%s: List of an unknown vault = %v, want not_found", name, err)
		}
		if _, err := srv.List(context.Background(), vaultName); errcode.Code(err) != errcode.Locked {
			t.Errorf("%s: List of a locked vault = %v, want locked", name, err)
		}
	}
}

func TestAccessPasswordRequired(t *testing.T) {
	fake := &clientFake{dir: newVaultDir(t)}
	addr := serve(t, fake)
	_, err := connect(t, addr, "")
	if errcode.Code(err) != errcode.WrongAccessPassword {
		t.Errorf("no access password: err=%v code=%q, want %q", err, errcode.Code(err), errcode.WrongAccessPassword)
	}
	_, err = connect(t, addr, "wrong")
	if errcode.Code(err) != errcode.WrongAccessPassword {
		t.Errorf("wrong access password: err=%v code=%q, want %q", err, errcode.Code(err), errcode.WrongAccessPassword)
	}
}

func TestServerDecryptHasNoVaultStorage(t *testing.T) {
	f, _ := newPlainFake(t)
	srv := mustConnect(t, serve(t, f), "")
	if _, ok := srv.(source.VaultStorage); ok {
		t.Error("a server-decrypt server offers VaultStorage; it has no ciphertext to give")
	}
	if _, ok := srv.(source.Unlocker); !ok {
		t.Error("a server-decrypt server must unlock vaults itself")
	}
	client := mustConnect(t, serve(t, &clientFake{dir: newVaultDir(t)}), accessPassword)
	if _, ok := client.(source.VaultStorage); !ok {
		t.Error("a client-decrypt server must offer VaultStorage")
	}
}

func TestWrongVaultPassword(t *testing.T) {
	f, _ := newPlainFake(t)
	for name, srv := range map[string]source.Source{
		"client-decrypt": mustConnect(t, serve(t, &clientFake{dir: newVaultDir(t)}), accessPassword),
		"server-decrypt": mustConnect(t, serve(t, f), ""),
	} {
		_, err := source.Unlock(context.Background(), srv, vaultName, "nope")
		if errcode.Code(err) != errcode.WrongPassword {
			t.Errorf("%s: err=%v code=%q, want %q", name, err, errcode.Code(err), errcode.WrongPassword)
		}
	}
}

// TestVaultKeyMatchesRemoteLocation pins RemoteLocation.passwordKey. The
// expected strings are what the Swift function returns, checked by running it.
func TestVaultKeyMatchesRemoteLocation(t *testing.T) {
	cases := []struct{ server, id, want string }{
		{"https://nas.local:8347", "abc123", "imagethat-server://vault/abc123?server=https://nas.local:8347"},
		{"http://127.0.0.1:8347", "a b/é+&=?", "imagethat-server://vault/a%20b/%C3%A9+&=%3F?server=http://127.0.0.1:8347"},
		{"https://nas.local:8347/sub%20x?q=1&r=2#f", "v", "imagethat-server://vault/v?server=https://nas.local:8347/sub%2520x?q%3D1%26r%3D2%23f"},
		{"http://[::1]:8000", "v", "imagethat-server://vault/v?server=http://%5B::1%5D:8000"},
	}
	for _, c := range cases {
		if got := passwordKey(c.server, c.id); got != c.want {
			t.Errorf("passwordKey(%q, %q) = %q, want %q", c.server, c.id, got, c.want)
		}
	}

	f, _ := newPlainFake(t)
	for name, srv := range map[string]source.Source{
		"client-decrypt": mustConnect(t, serve(t, &clientFake{dir: newVaultDir(t)}), accessPassword),
		"server-decrypt": mustConnect(t, serve(t, f), ""),
	} {
		got := srv.(interface{ VaultKey(string) string }).VaultKey(vaultName)
		if !strings.HasPrefix(got, "imagethat-server://vault/"+vaultID+"?server=http://127.0.0.1:") {
			t.Errorf("%s: VaultKey = %q", name, got)
		}
	}
}

func TestNormalizesAddress(t *testing.T) {
	cases := []struct {
		in, want string
		ok       bool
	}{
		{"nas.local:8347", "https://nas.local:8347", true},
		{"localhost:8347/", "http://localhost:8347", true},
		{" http://10.0.0.5:8347 ", "http://10.0.0.5:8347", true},
		{"ftp://x", "", false},
		{"", "", false},
		{"   ", "", false},
		{"127.0.0.1:9000", "http://127.0.0.1:9000", true},
		{"[::1]:8347", "http://[::1]:8347", true},
		{"https://nas.local///", "https://nas.local", true},
		{"nas.local", "https://nas.local", true},
	}
	for _, c := range cases {
		got, ok := NormalizeAddress(c.in)
		if got != c.want || ok != c.ok {
			t.Errorf("NormalizeAddress(%q) = %q, %v; want %q, %v", c.in, got, ok, c.want, c.ok)
		}
	}
	if _, err := connect(t, "ftp://x", ""); errcode.Code(err) != errcode.InvalidPath {
		t.Errorf("Connect with a bad address = %v, want invalid_path", err)
	}
}

func TestServerDecryptUnlocksAgainAfterIdleTimeout(t *testing.T) {
	f, _ := newPlainFake(t)
	v := unlock(t, mustConnect(t, serve(t, f), ""))
	sourcetest.Seed(t, v, "a.jpg", []byte("abc"))
	f.unlocked.Store(false) // the server's idle timeout
	entries, err := v.List(context.Background(), "")
	if err != nil || len(entries) != 1 {
		t.Fatalf("List after the idle timeout = %v, %v", entries, err)
	}
	if n := f.unlocks.Load(); n != 2 {
		t.Errorf("%d unlocks, want 2", n)
	}
}

func readAll(t *testing.T, src source.Source, p string) string {
	t.Helper()
	f, err := src.Open(context.Background(), p)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	b := make([]byte, f.Size())
	if _, err := f.ReadAt(b, 0); err != nil && !errors.Is(err, io.EOF) {
		t.Fatal(err)
	}
	return string(b)
}

func TestServerDecryptOverwriteAndAbort(t *testing.T) {
	f, dir := newPlainFake(t)
	v := unlock(t, mustConnect(t, serve(t, f), ""))
	ctx := context.Background()
	sourcetest.Seed(t, v, "d/a.jpg", []byte("old content"))

	w, err := v.(source.Writer).Create(ctx, "d/a.jpg")
	if err != nil {
		t.Fatal(err)
	}
	w.Write([]byte("new"))
	if got := readAll(t, v, "d/a.jpg"); got != "old content" {
		t.Errorf("before Close the file holds %q, want the old content", got)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Errorf("second Close = %v", err)
	}
	if got := readAll(t, v, "d/a.jpg"); got != "new" {
		t.Errorf("after Close the file holds %q, want %q", got, "new")
	}

	before := countFiles(t, dir)
	w, err = v.(source.Writer).Create(ctx, "d/a.jpg")
	if err != nil {
		t.Fatal(err)
	}
	w.Write([]byte("replacement"))
	ab := w.(source.Aborter)
	if err := ab.Abort(); err != nil {
		t.Fatal(err)
	}
	if err := ab.Abort(); err != nil {
		t.Errorf("second Abort = %v", err)
	}
	if got := readAll(t, v, "d/a.jpg"); got != "new" {
		t.Errorf("after Abort the file holds %q, want %q", got, "new")
	}
	if after := countFiles(t, dir); after != before {
		t.Errorf("%d files on the server after Abort, %d before", after, before)
	}
}

func TestServerDecryptCreateOverFolderFails(t *testing.T) {
	f, _ := newPlainFake(t)
	v := unlock(t, mustConnect(t, serve(t, f), ""))
	w := v.(source.Writer)
	if err := w.Mkdir(context.Background(), "album"); err != nil {
		t.Fatal(err)
	}
	sourcetest.Seed(t, v, "album/a.jpg", []byte("x"))
	out, err := w.Create(context.Background(), "album")
	if err != nil {
		t.Fatal(err)
	}
	out.Write([]byte("x"))
	if err := out.Close(); errcode.Code(err) != errcode.Exists {
		t.Errorf("Create over a folder: %v, want exists", err)
	}
	if got := readAll(t, v, "album/a.jpg"); got != "x" {
		t.Errorf("the folder lost its file: %q", got)
	}
}

func countFiles(t *testing.T, dir string) int {
	t.Helper()
	n := 0
	filepath.WalkDir(dir, func(p string, d os.DirEntry, _ error) error {
		if d != nil && !d.IsDir() {
			n++
		}
		return nil
	})
	return n
}

func TestClientDecryptStoresOnlyCiphertext(t *testing.T) {
	dir := newVaultDir(t)
	v := unlock(t, mustConnect(t, serve(t, &clientFake{dir: dir}), accessPassword))
	secret := []byte("a-very-recognisable-plaintext-marker")
	sourcetest.Seed(t, v, "secret-name.txt", secret)
	filepath.WalkDir(dir, func(p string, d os.DirEntry, _ error) error {
		if strings.Contains(p, "secret-name") {
			t.Errorf("plaintext name on the server: %s", p)
		}
		if d != nil && !d.IsDir() {
			if b, _ := os.ReadFile(p); bytes.Contains(b, secret) {
				t.Errorf("plaintext content on the server: %s", p)
			}
		}
		return nil
	})
}

func TestServerDecryptFailedMoveKeepsOldFile(t *testing.T) {
	f, dir := newPlainFake(t)
	v := unlock(t, mustConnect(t, serve(t, f), ""))
	sourcetest.Seed(t, v, "a.jpg", []byte("old content"))
	before := countFiles(t, dir)

	w, err := v.(source.Writer).Create(context.Background(), "a.jpg")
	if err != nil {
		t.Fatal(err)
	}
	w.Write([]byte("new"))
	f.failMove.Store(true)
	if err := w.Close(); err == nil {
		t.Fatal("Close succeeded although the move failed")
	}
	f.failMove.Store(false)
	if got := readAll(t, v, "a.jpg"); got != "old content" {
		t.Errorf("after a failed commit the file holds %q, want the old content", got)
	}
	if after := countFiles(t, dir); after != before {
		t.Errorf("%d files on the server after the failed commit, %d before", after, before)
	}
}

func TestServerDecryptNestedMissingFolders(t *testing.T) {
	f, _ := newPlainFake(t)
	v := unlock(t, mustConnect(t, serve(t, f), ""))
	// The server answers 500 for these; they are still not found.
	if _, err := v.List(context.Background(), "a/b/c"); errcode.Code(err) != errcode.NotFound {
		t.Errorf("List under a missing folder = %v, want not_found", err)
	}
	if _, err := v.Open(context.Background(), "a/b/c.jpg"); errcode.Code(err) != errcode.NotFound {
		t.Errorf("Open under a missing folder = %v, want not_found", err)
	}
	sourcetest.Seed(t, v, "a/b/c.jpg", []byte("deep"))
	if got := readAll(t, v, "a/b/c.jpg"); got != "deep" {
		t.Errorf("deep file holds %q", got)
	}
}

func TestServerDecryptReadAfterCloseStaysLocked(t *testing.T) {
	f, _ := newPlainFake(t)
	srv := mustConnect(t, serve(t, f), "")
	v, err := source.Unlock(context.Background(), srv, vaultName, vaultPassword)
	if err != nil {
		t.Fatal(err)
	}
	if err := v.Close(); err != nil {
		t.Fatal(err)
	}
	before := f.unlocks.Load()
	if _, err := v.List(context.Background(), ""); errcode.Code(err) != errcode.Locked {
		t.Errorf("List after Close = %v, want locked", err)
	}
	if n := f.unlocks.Load(); n != before || f.unlocked.Load() {
		t.Errorf("the vault was unlocked again after Close (%d unlocks, was %d)", n, before)
	}
}

// A cancelled context ends the body, so a blocked Write returns and a later
// Close cannot commit a partial file.
func TestServerDecryptCancelEndsWrite(t *testing.T) {
	f, _ := newPlainFake(t)
	v := unlock(t, mustConnect(t, serve(t, f), ""))
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	w, err := v.(source.Writer).Create(ctx, "partial.bin")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write([]byte("partial")); err != nil {
		t.Fatal(err)
	}
	cancel()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := w.Write([]byte("more")); err != nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("Write still succeeds after the context ended")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := w.Close(); err == nil {
		t.Error("Close after a cancel should fail, not commit")
	}
	if _, err := f.sess.FileSize("partial.bin"); err == nil {
		t.Error("the partial file was committed")
	}
}

func TestServerDecryptAbortReportsFailedDelete(t *testing.T) {
	f, _ := newPlainFake(t)
	v := unlock(t, mustConnect(t, serve(t, f), ""))
	w, err := v.(source.Writer).Create(context.Background(), "a.jpg")
	if err != nil {
		t.Fatal(err)
	}
	w.Write([]byte("x"))
	f.failDelete.Store(true)
	ab := w.(source.Aborter)
	if err := ab.Abort(); err == nil {
		t.Error("Abort = nil although the hidden file could not be deleted")
	}
	if err := ab.Abort(); err == nil {
		t.Error("repeat Abort = nil, want the first result")
	}
}

func TestNameAndNormalize(t *testing.T) {
	cfg := source.Config{Values: map[string]string{"address": "nas.local:8347"}}
	if got := Default.DisplayName(cfg); got != "nas.local" {
		t.Errorf("DisplayName = %q", got)
	}
	if got := Default.Normalize(cfg.Values)["address"]; got != "https://nas.local:8347" {
		t.Errorf("Normalize = %q", got)
	}
}
