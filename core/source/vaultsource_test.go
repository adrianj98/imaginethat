package source_test

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/source/folder"
	"github.com/adrianm/imagethat/core/source/sourcetest"
	"github.com/adrianm/imagethat/core/vault"
)

const testPassword = "pw-for-tests"

func connectFolder(t *testing.T, dir string) source.Source {
	t.Helper()
	src, err := folder.Default.Connect(context.Background(), source.Config{ID: "f", Values: map[string]string{"path": dir}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { src.Close() })
	return src
}

// newVault makes an empty vault in a "v" folder of a fresh temp folder and
// returns the folder source around it and the unlocked vault.
func newVault(t *testing.T) (parent string, folderSrc, vaultSrc source.Source) {
	t.Helper()
	parent = t.TempDir()
	vdir := filepath.Join(parent, "v")
	if err := os.Mkdir(vdir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := vault.Init(vault.NewLocalFS(vdir), testPassword); err != nil {
		t.Fatal(err)
	}
	folderSrc = connectFolder(t, parent)
	vaultSrc, err := source.Unlock(context.Background(), folderSrc, "v", testPassword)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { vaultSrc.Close() })
	return parent, folderSrc, vaultSrc
}

func TestVaultContract(t *testing.T) {
	sourcetest.Run(t, func(t *testing.T) source.Source {
		_, _, v := newVault(t)
		return v
	})
}

func TestMarkVaultRoots(t *testing.T) {
	ctx := context.Background()
	parent, fsrc, _ := newVault(t)
	if err := os.Mkdir(filepath.Join(parent, "plain"), 0o755); err != nil {
		t.Fatal(err)
	}
	// Start from entries with the flag cleared, as a source that does not
	// mark vaults itself would give them.
	entries := []source.Entry{
		{Name: "v", Kind: source.KindDir},
		{Name: "plain", Kind: source.KindDir},
		{Name: "a.jpg", Kind: source.KindImage},
	}
	got := source.MarkVaultRoots(ctx, fsrc, "", entries)
	if !got[0].VaultRoot || got[1].VaultRoot || got[2].VaultRoot {
		t.Errorf("VaultRoot flags = %v %v %v, want true false false", got[0].VaultRoot, got[1].VaultRoot, got[2].VaultRoot)
	}

	// A source without VaultStorage gets no marks.
	_, _, v := newVault(t)
	got = source.MarkVaultRoots(ctx, plainOnly{v}, "", []source.Entry{{Name: "v", Kind: source.KindDir}})
	if got[0].VaultRoot {
		t.Error("marked a vault in a source without VaultStorage")
	}
}

// plainOnly hides every optional capability of its source.
type plainOnly struct{ source.Source }

type readOnlyStorage struct {
	source.Source
	root string
}

func (r readOnlyStorage) VaultFS(root string) (vault.VFS, error) {
	return vault.NewLocalFS(filepath.Join(r.root, root)), nil
}
func (r readOnlyStorage) VaultKey(root string) string { return root }

// roVFS hides the write half of a LocalFS.
type roVFS struct{ vault.VFS }

type roStorage struct{ readOnlyStorage }

func (r roStorage) VaultFS(root string) (vault.VFS, error) {
	v, _ := r.readOnlyStorage.VaultFS(root)
	return roVFS{v}, nil
}

func TestReadOnlyStorageGivesReadOnlyVault(t *testing.T) {
	parent, fsrc, _ := newVault(t)
	v, err := source.Unlock(context.Background(), roStorage{readOnlyStorage{fsrc, parent}}, "v", testPassword)
	if err != nil {
		t.Fatal(err)
	}
	defer v.Close()
	if _, ok := v.(source.Writer); ok {
		t.Error("vault over read-only storage implements Writer")
	}
	if _, ok := v.(source.Cacher); !ok {
		t.Error("vault does not implement Cacher")
	}
}

func TestWrongPassword(t *testing.T) {
	_, fsrc, _ := newVault(t)
	_, err := source.Unlock(context.Background(), fsrc, "v", "nope")
	if errcode.Code(err) != errcode.WrongPassword {
		t.Errorf("err=%v code=%q, want %q", err, errcode.Code(err), errcode.WrongPassword)
	}
}

func TestUnlockWithoutVaultStorage(t *testing.T) {
	_, _, v := newVault(t)
	if _, err := source.Unlock(context.Background(), plainOnly{v}, "v", testPassword); err == nil {
		t.Error("Unlock succeeded on a source without VaultStorage")
	}
}

func TestOpensExistingFixture(t *testing.T) {
	ctx := context.Background()
	fsrc := connectFolder(t, filepath.Join("..", "vault", "testdata"))
	v, err := source.Unlock(ctx, fsrc, "vault", "test-password-123")
	if err != nil {
		t.Fatal(err)
	}
	defer v.Close()
	entries, err := v.List(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, e := range entries {
		names = append(names, e.Name)
	}
	sort.Strings(names)
	want := []string{"block-4095.bin", "block-4096.bin", "block-4097.bin", "block-8192.bin", "clip.mp4",
		"emptydir", "empty.bin", "large.bin", "onebyte.bin", "photo.jpg", "photo.png", "subdir"}
	for _, w := range want {
		i := sort.SearchStrings(names, w)
		if i == len(names) || names[i] != w {
			t.Errorf("fixture listing lacks %q (got %v)", w, names)
		}
	}
	for _, e := range entries {
		if e.Name == "clip.mp4" && (e.Kind != source.KindVideo || e.ContentType != "video/mp4" || e.Size != 60000) {
			t.Errorf("clip.mp4 = %+v", e)
		}
		if e.Name == "subdir" && e.Kind != source.KindDir {
			t.Errorf("subdir = %+v", e)
		}
	}
}

func TestSavedPasswordKeyIsStable(t *testing.T) {
	parent := t.TempDir()
	fsrc := connectFolder(t, parent)
	vs, ok := fsrc.(source.VaultStorage)
	if !ok {
		t.Fatal("folder is not VaultStorage")
	}
	want, _ := filepath.Abs(filepath.Join(parent, "v"))
	if got := vs.VaultKey("v"); got != want {
		t.Errorf("VaultKey = %q, want %q", got, want)
	}
}

func TestVaultAbortLeavesNothing(t *testing.T) {
	ctx := context.Background()
	parent, _, v := newVault(t)
	w, err := v.(source.Writer).Create(ctx, "a/b.jpg")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write([]byte("partial")); err != nil {
		t.Fatal(err)
	}
	if err := w.(source.Aborter).Abort(); err != nil {
		t.Fatal(err)
	}
	entries, err := v.List(ctx, "a")
	if err != nil || len(entries) != 0 {
		t.Errorf("after Abort a holds %+v, %v; want nothing", entries, err)
	}
	assertNoVaultTemps(t, filepath.Join(parent, "v"))
}

// assertNoVaultTemps fails if any in-flight ciphertext temp file remains.
func assertNoVaultTemps(t *testing.T, vdir string) {
	t.Helper()
	filepath.WalkDir(vdir, func(p string, d os.DirEntry, _ error) error {
		if d != nil && strings.HasPrefix(d.Name(), ".imagethat-") {
			t.Errorf("temp file left: %s", p)
		}
		return nil
	})
}

func TestVaultWriterRepeatCallsDoNotBlock(t *testing.T) {
	cases := []struct {
		name  string
		first func(w io.WriteCloser) error
		then  func(w io.WriteCloser) error
		keeps string // content of a.jpg afterwards
	}{
		{"CloseThenAbort", func(w io.WriteCloser) error { return w.Close() }, func(w io.WriteCloser) error { return w.(source.Aborter).Abort() }, "new"},
		{"AbortThenClose", func(w io.WriteCloser) error { return w.(source.Aborter).Abort() }, func(w io.WriteCloser) error { return w.Close() }, "original"},
		{"CloseThenClose", func(w io.WriteCloser) error { return w.Close() }, func(w io.WriteCloser) error { return w.Close() }, "new"},
		{"AbortThenAbort", func(w io.WriteCloser) error { return w.(source.Aborter).Abort() }, func(w io.WriteCloser) error { return w.(source.Aborter).Abort() }, "original"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			parent, _, v := newVault(t)
			sourcetest.Seed(t, v, "a.jpg", []byte("original"))
			w := writeVault(t, v, "a.jpg", "new")
			done := make(chan [2]error, 1)
			go func() { done <- [2]error{c.first(w), c.then(w)} }()
			select {
			case got := <-done:
				if got[0] != got[1] {
					t.Errorf("first call returned %v, repeat returned %v; want the same", got[0], got[1])
				}
			case <-time.After(5 * time.Second):
				t.Fatal("repeat call blocked")
			}
			if got := readVault(t, v, "a.jpg"); got != c.keeps {
				t.Errorf("a.jpg holds %q, want %q", got, c.keeps)
			}
			assertNoVaultTemps(t, filepath.Join(parent, "v"))
		})
	}
}

func TestNoPlaintextOnDisk(t *testing.T) {
	ctx := context.Background()
	marker := bytes.Repeat([]byte("PLAINTEXT-MARKER-0123456789"), 400) // spans several blocks
	tmpBefore := listNames(t, os.TempDir())
	parent, _, v := newVault(t)

	w, err := v.(source.Writer).Create(ctx, "secret/marker name.jpg")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write(marker); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	f, err := v.Open(ctx, "secret/marker name.jpg")
	if err != nil {
		t.Fatal(err)
	}
	got, err := io.ReadAll(io.NewSectionReader(f, 0, f.Size()))
	f.Close()
	if err != nil || !bytes.Equal(got, marker) {
		t.Fatalf("read back %d bytes, %v", len(got), err)
	}

	scan := func(root string, skip map[string]bool) {
		filepath.WalkDir(root, func(p string, d os.DirEntry, _ error) error {
			if d == nil {
				return nil
			}
			if skip[p] {
				return filepath.SkipDir
			}
			if strings.Contains(d.Name(), "marker name") {
				t.Errorf("plaintext name on disk: %s", p)
			}
			if d.Type().IsRegular() {
				if b, err := os.ReadFile(p); err == nil && bytes.Contains(b, []byte("PLAINTEXT-MARKER")) {
					t.Errorf("plaintext content on disk: %s", p)
				}
			}
			return nil
		})
	}
	scan(filepath.Join(parent, "v"), nil)
	for name := range listNames(t, os.TempDir()) {
		if tmpBefore[name] {
			continue
		}
		p := filepath.Join(os.TempDir(), name)
		if strings.HasPrefix(parent, p+string(filepath.Separator)) {
			continue // this test's own vault folder, scanned above
		}
		scan(p, nil)
	}
}

func listNames(t *testing.T, dir string) map[string]bool {
	t.Helper()
	des, _ := os.ReadDir(dir)
	m := map[string]bool{}
	for _, de := range des {
		m[de.Name()] = true
	}
	return m
}

func writeVault(t *testing.T, v source.Source, p, data string) io.WriteCloser {
	t.Helper()
	w, err := v.(source.Writer).Create(context.Background(), p)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write([]byte(data)); err != nil {
		t.Fatal(err)
	}
	return w
}

func readVault(t *testing.T, v source.Source, p string) string {
	t.Helper()
	f, err := v.Open(context.Background(), p)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	b, err := io.ReadAll(io.NewSectionReader(f, 0, f.Size()))
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestVaultCreateOverwrites(t *testing.T) {
	_, _, v := newVault(t)
	sourcetest.Seed(t, v, "d/a.jpg", []byte("old content"))
	w := writeVault(t, v, "d/a.jpg", "new")
	if got := readVault(t, v, "d/a.jpg"); got != "old content" {
		t.Errorf("before Close the file holds %q, want the old content", got)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if got := readVault(t, v, "d/a.jpg"); got != "new" {
		t.Errorf("after Close the file holds %q, want %q", got, "new")
	}
}

func TestVaultAbortKeepsOriginal(t *testing.T) {
	_, _, v := newVault(t)
	sourcetest.Seed(t, v, "a.jpg", []byte("original"))
	w := writeVault(t, v, "a.jpg", "replacement")
	if err := w.(source.Aborter).Abort(); err != nil {
		t.Fatal(err)
	}
	if got := readVault(t, v, "a.jpg"); got != "original" {
		t.Errorf("after Abort the file holds %q, want %q", got, "original")
	}
}

// unlocking is a fake that unlocks vaults itself.
type unlocking struct {
	*fake
	gotRoot, gotPassword string
	result               source.Source
}

func (u *unlocking) Unlock(_ context.Context, root, password string) (source.Source, error) {
	u.gotRoot, u.gotPassword = root, password
	return u.result, nil
}

func TestUnlockPrefersUnlocker(t *testing.T) {
	want := newFake()
	u := &unlocking{fake: newFake(), result: want}
	got, err := source.Unlock(context.Background(), u, "v", "pw")
	if err != nil {
		t.Fatal(err)
	}
	if got != source.Source(want) || u.gotRoot != "v" || u.gotPassword != "pw" {
		t.Errorf("Unlock = %v with root %q password %q", got, u.gotRoot, u.gotPassword)
	}
}
