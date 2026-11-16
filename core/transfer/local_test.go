package transfer

import (
	"bytes"
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestLocalRoundTrip(t *testing.T) {
	s, _ := newVault(t, nil)
	want := pattern(30, 300_000)
	mustCopy(t, s, "photo.jpg", mem(want))

	root := t.TempDir()
	res, err := Copy(context.Background(), LocalDest(root), "out/photo.jpg", s.Opener("photo.jpg"), quick())
	if err != nil || res.Skipped || res.Size != int64(len(want)) {
		t.Fatalf("copy out: %+v, %v", res, err)
	}
	got, err := os.ReadFile(filepath.Join(root, "out", "photo.jpg"))
	if err != nil || !bytes.Equal(got, want) {
		t.Fatalf("on disk: %v, equal %v", err, bytes.Equal(got, want))
	}
	if left := temps(t, root); len(left) > 0 {
		t.Errorf("temp files left: %v", left)
	}
	if res, err := Copy(context.Background(), LocalDest(root), "out/photo.jpg", s.Opener("photo.jpg"), quick()); err != nil || !res.Skipped {
		t.Errorf("second copy: %+v, %v; want skipped", res, err)
	}
}

func TestLocalRefusesExisting(t *testing.T) {
	root := t.TempDir()
	d := LocalDest(root)
	if _, err := d.Put(context.Background(), "a.txt", strings.NewReader("first")); err != nil {
		t.Fatal(err)
	}
	if _, err := d.Put(context.Background(), "a.txt", strings.NewReader("second")); !errors.Is(err, fs.ErrExist) {
		t.Fatalf("err = %v, want fs.ErrExist", err)
	}
	if got, _ := os.ReadFile(filepath.Join(root, "a.txt")); string(got) != "first" {
		t.Errorf("the existing file now holds %q", got)
	}
	if left := temps(t, root); len(left) > 0 {
		t.Errorf("temp files left: %v", left)
	}
}

func TestLocalRefusesEscape(t *testing.T) {
	d := LocalDest(t.TempDir())
	for _, p := range []string{"../x", "a/../../x", "/etc/x", ""} {
		if _, err := d.Put(context.Background(), p, strings.NewReader("x")); !errors.Is(err, fs.ErrInvalid) {
			t.Errorf("Put(%q) = %v, want fs.ErrInvalid", p, err)
		}
	}
}

func TestLocalFailedWriteLeavesNothing(t *testing.T) {
	root := t.TempDir()
	d := LocalDest(root).(*localDest)
	d.wrap = func(f tempFile) tempFile { return failingTemp{f} }
	if _, err := d.Put(context.Background(), "x.bin", bytes.NewReader(pattern(1, 100_000))); !errors.Is(err, syscall.EIO) {
		t.Fatalf("err = %v, want EIO", err)
	}
	if _, err := os.Stat(filepath.Join(root, "x.bin")); !errors.Is(err, fs.ErrNotExist) {
		t.Error("a failed write left the file")
	}
	if left := temps(t, root); len(left) > 0 {
		t.Errorf("temp files left: %v", left)
	}
}

type failingTemp struct{ tempFile }

func (failingTemp) Write([]byte) (int, error) { return 0, syscall.EIO }

func TestLocalCancelLeavesNothing(t *testing.T) {
	root := t.TempDir()
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := LocalDest(root).Put(ctx, "c.bin", bytes.NewReader(pattern(2, 100_000))); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want context.Canceled", err)
	}
	if entries, _ := os.ReadDir(root); len(entries) != 0 {
		t.Errorf("left %v", entries)
	}
}

func TestLocalSweepsStaleTemps(t *testing.T) {
	root := t.TempDir()
	old := filepath.Join(root, ".imagethat-upload-old")
	fresh := filepath.Join(root, ".imagethat-upload-fresh")
	for _, p := range []string{old, fresh} {
		if err := os.WriteFile(p, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	day := time.Now().Add(-25 * time.Hour)
	if err := os.Chtimes(old, day, day); err != nil {
		t.Fatal(err)
	}
	if _, err := LocalDest(root).Put(context.Background(), "new.txt", strings.NewReader("x")); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(old); !errors.Is(err, fs.ErrNotExist) {
		t.Error("a day-old temp file was not removed")
	}
	if _, err := os.Stat(fresh); err != nil {
		t.Error("a fresh temp file (maybe another copy's) was removed")
	}
}

func TestLocalSizeAndRemove(t *testing.T) {
	root := t.TempDir()
	d := LocalDest(root)
	if _, err := d.Size(context.Background(), "none"); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("Size of nothing = %v, want fs.ErrNotExist", err)
	}
	if _, err := d.Put(context.Background(), "f", strings.NewReader("12345")); err != nil {
		t.Fatal(err)
	}
	if n, err := d.Size(context.Background(), "f"); n != 5 || err != nil {
		t.Errorf("Size = %d, %v", n, err)
	}
	if err := d.Remove(context.Background(), "f"); err != nil {
		t.Fatal(err)
	}
	if _, err := d.Size(context.Background(), "f"); !errors.Is(err, fs.ErrNotExist) {
		t.Error("Remove left the file")
	}
}

// An export to a plain folder is for people: others on the Mac or the share
// must be able to read it, as Finder's copies are.
func TestLocalFilesAreReadableByOthers(t *testing.T) {
	root := t.TempDir()
	if _, err := LocalDest(root).Put(context.Background(), "p.jpg", strings.NewReader("x")); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(filepath.Join(root, "p.jpg"))
	if err != nil {
		t.Fatal(err)
	}
	if perm := info.Mode().Perm(); perm != 0o644 {
		t.Errorf("mode %v, want 0644", perm)
	}
}

// A batch of copies into one folder sweeps it for stale temp files once, not
// once per file: each copy gets its own LocalDest, and a folder of thousands
// of files on a share would be read thousands of times.
func TestLocalSweepsEachFolderOncePerRun(t *testing.T) {
	root := t.TempDir()
	if _, err := LocalDest(root).Put(context.Background(), "first.txt", strings.NewReader("x")); err != nil {
		t.Fatal(err)
	}
	old := filepath.Join(root, tempPrefix+"later")
	if err := os.WriteFile(old, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	day := time.Now().Add(-25 * time.Hour)
	if err := os.Chtimes(old, day, day); err != nil {
		t.Fatal(err)
	}
	if _, err := LocalDest(root).Put(context.Background(), "second.txt", strings.NewReader("x")); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(old); err != nil {
		t.Error("the folder was swept a second time")
	}
}
