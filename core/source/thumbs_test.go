package source_test

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"

	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/thumb"
)

type fakeDecoder struct {
	images atomic.Int32
	out    []byte
}

func (d *fakeDecoder) Image([]byte, string, int) ([]byte, error) {
	d.images.Add(1)
	return d.out, nil
}
func (d *fakeDecoder) Video(thumb.File, string, int) ([]byte, error) { return nil, thumb.ErrNoPreview }

// thumbnailer is a source that makes its own thumbnails.
type thumbnailer struct{ *fake }

func (thumbnailer) Thumbnail(context.Context, string, int) ([]byte, error) {
	return []byte("FROM-THUMBNAILER"), nil
}

func TestThumbnailerPreferred(t *testing.T) {
	ctx := context.Background()
	m := plainManager(t)
	dec := &fakeDecoder{out: []byte("FROM-DECODER")}
	m.SetDecoder(dec)

	withT := thumbnailer{newFake()}
	withT.Seed("a.heic", []byte("data"))
	got, err := m.Thumbnail(ctx, addSource(t, m, withT), "a.heic", 256)
	if err != nil || string(got) != "FROM-THUMBNAILER" {
		t.Fatalf("Thumbnailer source: %q, %v", got, err)
	}
	if dec.images.Load() != 0 {
		t.Error("decoder used although the source has a Thumbnailer")
	}

	plain := newFake()
	plain.Seed("a.heic", []byte("data"))
	got, err = m.Thumbnail(ctx, addSource(t, m, plain), "a.heic", 256)
	if err != nil || string(got) != "FROM-DECODER" {
		t.Fatalf("plain source: %q, %v", got, err)
	}
}

func TestVaultThumbnailStaysSealed(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	m, _ := newManager(t, dir, newMemHost())
	marker := []byte("SEALED-MARKER-THUMB")
	dec := &fakeDecoder{out: marker}
	m.SetDecoder(dec)

	pid, err := m.Add(ctx, "folder", map[string]string{"path": vaultFolder(t)})
	if err != nil {
		t.Fatal(err)
	}
	vid, err := m.UnlockVault(ctx, pid, "v", testPassword, false)
	if err != nil {
		t.Fatal(err)
	}
	vs, _ := m.Source(vid)
	w, err := vs.(source.Writer).Create(ctx, "a.heic")
	if err != nil {
		t.Fatal(err)
	}
	w.Write([]byte("HEIC-PLAINTEXT"))
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}

	got, err := m.Thumbnail(ctx, vid, "a.heic", 256)
	if err != nil || !bytes.Equal(got, marker) {
		t.Fatalf("thumbnail %q, %v", got, err)
	}
	var files int
	filepath.WalkDir(filepath.Join(dir, "thumbnails"), func(p string, e os.DirEntry, err error) error {
		if err == nil && !e.IsDir() {
			files++
		}
		return nil
	})
	if files == 0 {
		t.Fatal("no thumbnail reached the disk tier")
	}
	for _, m := range [][]byte{marker, []byte("HEIC-PLAINTEXT")} {
		if found := scanFor(t, m, dir); len(found) > 0 {
			t.Errorf("%q on disk in the clear: %v", m, found)
		}
	}

	// Locking closes the memory tier; the sealed disk copy answers after unlock.
	if err := m.LockVault(vid); err != nil {
		t.Fatal(err)
	}
	vid, err = m.UnlockVault(ctx, pid, "v", testPassword, false)
	if err != nil {
		t.Fatal(err)
	}
	got, err = m.Thumbnail(ctx, vid, "a.heic", 256)
	if err != nil || !bytes.Equal(got, marker) {
		t.Fatalf("after unlock: %q, %v", got, err)
	}
	if n := dec.images.Load(); n != 1 {
		t.Errorf("decoder ran %d times, want 1 (second answer from disk)", n)
	}
}
