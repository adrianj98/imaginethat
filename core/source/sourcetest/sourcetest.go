// Package sourcetest is the contract suite every source.Source passes.
package sourcetest

import (
	"bytes"
	"context"
	"errors"
	"io"
	"testing"

	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/source"
)

// Seeder puts a file into a source that is not a source.Writer.
type Seeder interface {
	Seed(path string, data []byte) error
}

// Seed creates path with data, through the Writer when the source has one and
// the Seeder otherwise. It fails the test if the source has neither.
func Seed(t *testing.T, src source.Source, path string, data []byte) {
	t.Helper()
	if w, ok := src.(source.Writer); ok {
		f, err := w.Create(context.Background(), path)
		if err != nil {
			t.Fatalf("Create(%q): %v", path, err)
		}
		if _, err := f.Write(data); err != nil {
			t.Fatalf("write %q: %v", path, err)
		}
		if err := f.Close(); err != nil {
			t.Fatalf("close %q: %v", path, err)
		}
		return
	}
	s, ok := src.(Seeder)
	if !ok {
		t.Fatalf("%T is neither a source.Writer nor a sourcetest.Seeder", src)
	}
	if err := s.Seed(path, data); err != nil {
		t.Fatalf("Seed(%q): %v", path, err)
	}
}

// Run checks the contract against a fresh, empty source from newSource.
func Run(t *testing.T, newSource func(t *testing.T) source.Source) {
	ctx := context.Background()
	fresh := func(t *testing.T) source.Source {
		t.Helper()
		src := newSource(t)
		t.Cleanup(func() { src.Close() })
		return src
	}
	photo := bytes.Repeat([]byte("0123456789"), 10)
	clip := []byte("video bytes")

	t.Run("List", func(t *testing.T) {
		src := fresh(t)
		Seed(t, src, "photo.jpg", photo)
		Seed(t, src, "sub/clip.mp4", clip)
		Seed(t, src, "notes.txt", []byte("hi"))

		entries, err := src.List(ctx, "")
		if err != nil {
			t.Fatal(err)
		}
		got := map[string]source.Entry{}
		for _, e := range entries {
			got[e.Name] = e
		}
		if len(got) != 3 {
			t.Fatalf("root has %d entries, want 3: %+v", len(got), entries)
		}
		if e := got["photo.jpg"]; e.Size != int64(len(photo)) || e.Kind != source.KindImage {
			t.Errorf("photo.jpg = %+v", e)
		}
		if e := got["notes.txt"]; e.Size != 2 || e.Kind != source.KindOther {
			t.Errorf("notes.txt = %+v", e)
		}
		if e := got["sub"]; e.Kind != source.KindDir {
			t.Errorf("sub = %+v", e)
		}

		sub, err := src.List(ctx, "sub")
		if err != nil {
			t.Fatal(err)
		}
		if len(sub) != 1 || sub[0].Name != "clip.mp4" || sub[0].Kind != source.KindVideo || sub[0].Size != int64(len(clip)) {
			t.Errorf("sub listing = %+v", sub)
		}
	})

	t.Run("OpenSize", func(t *testing.T) {
		src := fresh(t)
		Seed(t, src, "photo.jpg", photo)
		f, err := src.Open(ctx, "photo.jpg")
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		if f.Size() != int64(len(photo)) {
			t.Errorf("Size() = %d, want %d", f.Size(), len(photo))
		}
	})

	t.Run("ReadAt", func(t *testing.T) {
		src := fresh(t)
		Seed(t, src, "photo.jpg", photo)
		f, err := src.Open(ctx, "photo.jpg")
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()

		buf := make([]byte, 10)
		if n, err := f.ReadAt(buf, 0); n != 10 || (err != nil && err != io.EOF) || !bytes.Equal(buf, photo[:10]) {
			t.Errorf("start: n=%d err=%v data=%q", n, err, buf)
		}
		if n, err := f.ReadAt(buf, 40); n != 10 || (err != nil && err != io.EOF) || !bytes.Equal(buf, photo[40:50]) {
			t.Errorf("middle: n=%d err=%v data=%q", n, err, buf)
		}
		n, err := f.ReadAt(buf, int64(len(photo))-4)
		if n != 4 || err != io.EOF || !bytes.Equal(buf[:n], photo[len(photo)-4:]) {
			t.Errorf("straddling end: n=%d err=%v data=%q", n, err, buf[:n])
		}
		if n, err := f.ReadAt(buf, int64(len(photo))+5); n != 0 || err != io.EOF {
			t.Errorf("past end: n=%d err=%v, want 0 and io.EOF", n, err)
		}
	})

	t.Run("Missing", func(t *testing.T) {
		src := fresh(t)
		_, err := src.List(ctx, "no/such/dir")
		if err == nil || errcode.Code(err) != errcode.NotFound {
			t.Errorf("List of a missing path: err=%v code=%q, want %q", err, errcode.Code(err), errcode.NotFound)
		}
		_, err = src.Open(ctx, "no/such/file.jpg")
		if err == nil || errcode.Code(err) != errcode.NotFound {
			t.Errorf("Open of a missing path: err=%v code=%q, want %q", err, errcode.Code(err), errcode.NotFound)
		}
	})

	t.Run("Writer", func(t *testing.T) {
		src := fresh(t)
		w, ok := src.(source.Writer)
		if !ok {
			t.Skip("source is read-only")
		}
		if err := w.Mkdir(ctx, "album"); err != nil {
			t.Fatal(err)
		}
		Seed(t, src, "album/a.jpg", photo)
		if !has(t, src, "album", "a.jpg") {
			t.Fatal("created file not listed")
		}

		if err := w.Rename(ctx, "album/a.jpg", "album/b.jpg"); err != nil {
			t.Fatal(err)
		}
		if has(t, src, "album", "a.jpg") || !has(t, src, "album", "b.jpg") {
			t.Error("rename did not move the file")
		}
		f, err := src.Open(ctx, "album/b.jpg")
		if err != nil {
			t.Fatal(err)
		}
		got := make([]byte, len(photo))
		if _, err := f.ReadAt(got, 0); err != nil && !errors.Is(err, io.EOF) {
			t.Fatal(err)
		}
		f.Close()
		if !bytes.Equal(got, photo) {
			t.Error("renamed file has different content")
		}

		if err := w.Delete(ctx, "album/b.jpg"); err != nil {
			t.Fatal(err)
		}
		if has(t, src, "album", "b.jpg") {
			t.Error("deleted file still listed")
		}
		if _, err := src.Open(ctx, "album/b.jpg"); errcode.Code(err) != errcode.NotFound {
			t.Errorf("Open after delete: %v, want not_found", err)
		}
	})
}

func has(t *testing.T, src source.Source, dir, name string) bool {
	t.Helper()
	entries, err := src.List(context.Background(), dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if e.Name == name {
			return true
		}
	}
	return false
}
