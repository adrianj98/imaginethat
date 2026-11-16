package server

import (
	"bytes"
	"context"
	"errors"
	"io"
	"io/fs"
	"path/filepath"
	"strings"
	"testing"

	"github.com/adrianm/imagethat/core/remote"
	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// The Go client against a server-decrypt server: the server holds the key,
// the client sends and receives plaintext.

func plainSetup(t *testing.T) (*Server, string, string, *remote.Client) {
	t.Helper()
	srv, root := newTestServer(t)
	ts := serve(t, srv)
	t.Cleanup(ts.Close)
	rc, err := remote.New(ts.URL, remote.Options{})
	if err != nil {
		t.Fatal(err)
	}
	return srv, root, newClient(t, srv).vaultID(), rc
}

func readPlain(t *testing.T, v *remote.PlainVault, p string) ([]byte, error) {
	t.Helper()
	r := xfer.NewReader(context.Background(), v.Opener(p), xfer.Options{ChunkSize: 100_000})
	defer r.Close()
	return io.ReadAll(r)
}

func TestPlainVaultUnlock(t *testing.T) {
	_, _, id, rc := plainSetup(t)
	ctx := context.Background()
	if _, err := rc.UnlockVault(ctx, id, "not the password"); !errors.Is(err, remote.ErrWrongPassword) {
		t.Errorf("wrong password: %v", err)
	}
	if _, err := rc.UnlockVault(ctx, "nope", fixturePassword); !errors.Is(err, remote.ErrNotFound) {
		t.Errorf("unknown vault: %v", err)
	}
	if _, err := rc.UnlockVault(ctx, id, fixturePassword); err != nil {
		t.Fatalf("unlock: %v", err)
	}
}

func TestPlainVaultRoundTrip(t *testing.T) {
	_, root, id, rc := plainSetup(t)
	ctx := context.Background()
	v, err := rc.UnlockVault(ctx, id, fixturePassword)
	if err != nil {
		t.Fatal(err)
	}
	want := payload(1<<20 + 77)
	if n, err := v.Upload(ctx, "", "up.bin", bytes.NewReader(want)); err != nil || n != int64(len(want)) {
		t.Fatalf("upload: %d, %v", n, err)
	}
	if n, err := v.FileSize(ctx, "up.bin"); err != nil || n != int64(len(want)) {
		t.Errorf("FileSize = %d, %v", n, err)
	}
	if _, err := v.FileSize(ctx, "none.bin"); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("FileSize of nothing = %v, want fs.ErrNotExist", err)
	}
	got, err := readPlain(t, v, "up.bin")
	if err != nil || !bytes.Equal(got, want) {
		t.Fatalf("ranged read back: %v, equal %v", err, bytes.Equal(got, want))
	}
	local, err := vault.OpenLocal(filepath.Join(root, "myvault"), fixturePassword)
	if err != nil {
		t.Fatal(err)
	}
	defer local.Close()
	if got, err := local.ReadFile("up.bin"); err != nil || !bytes.Equal(got, want) {
		t.Errorf("on the server's disk: %v, equal %v", err, bytes.Equal(got, want))
	}

	if _, err := v.Upload(ctx, "", "up.bin", strings.NewReader("other")); !errors.Is(err, fs.ErrExist) {
		t.Errorf("upload over an existing file = %v, want fs.ErrExist", err)
	}
	if err := v.Remove(ctx, "up.bin"); err != nil {
		t.Fatal(err)
	}
	if _, err := v.FileSize(ctx, "up.bin"); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("after Remove: %v", err)
	}
}

// The server locks idle sessions; the client unlocks again and carries on.
func TestPlainVaultUnlocksAgainAfterServerExpiry(t *testing.T) {
	srv, _, id, rc := plainSetup(t)
	ctx := context.Background()
	v, err := rc.UnlockVault(ctx, id, fixturePassword)
	if err != nil {
		t.Fatal(err)
	}
	srv.sessions.closeAll()
	if _, err := v.Upload(ctx, "", "after.bin", strings.NewReader("hi")); err != nil {
		t.Fatalf("upload after the server dropped the session: %v", err)
	}
	srv.sessions.closeAll()
	if got, err := readPlain(t, v, "after.bin"); err != nil || string(got) != "hi" {
		t.Fatalf("read after the server dropped the session: %q, %v", got, err)
	}
}

// A source that fails partway must break the upload off. Ending the body
// normally would have the server save a short file under the real name.
func TestPlainVaultFailedSourceLeavesNothing(t *testing.T) {
	_, root, id, rc := plainSetup(t)
	ctx := context.Background()
	v, err := rc.UnlockVault(ctx, id, fixturePassword)
	if err != nil {
		t.Fatal(err)
	}
	failing := io.MultiReader(bytes.NewReader(payload(300_000)), errReader{errors.New("disk gone")})
	if _, err := v.Upload(ctx, "", "half.bin", failing); err == nil {
		t.Fatal("an upload whose source failed reported success")
	}
	if _, err := v.FileSize(ctx, "half.bin"); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("after a failed upload: %v, want no file", err)
	}
	if left := tempsUnder(root); len(left) > 0 {
		// The server notices the broken body at once; allow it a moment.
		r := &rig{leftovers: func() []string { return tempsUnder(root) }}
		r.assertNoLeftovers(t)
	}
}

type errReader struct{ err error }

func (e errReader) Read([]byte) (int, error) { return 0, e.err }

// Locking forgets the password: the vault is locked on the server and stays
// locked, rather than being unlocked again by the next request.
func TestPlainVaultLockStaysLocked(t *testing.T) {
	_, _, id, rc := plainSetup(t)
	ctx := context.Background()
	v, err := rc.UnlockVault(ctx, id, fixturePassword)
	if err != nil {
		t.Fatal(err)
	}
	if err := v.Lock(ctx); err != nil {
		t.Fatalf("Lock: %v", err)
	}
	if _, err := v.FileSize(ctx, "anything.bin"); !errors.Is(err, remote.ErrLocked) {
		t.Errorf("a request after Lock: %v, want ErrLocked", err)
	}
	if _, err := v.Upload(ctx, "", "after-lock.bin", strings.NewReader("x")); !errors.Is(err, remote.ErrLocked) {
		t.Errorf("an upload after Lock: %v, want ErrLocked", err)
	}
}
