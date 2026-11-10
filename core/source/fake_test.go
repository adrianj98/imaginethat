package source_test

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"io/fs"
	"path"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/source/sourcetest"
	"github.com/adrianm/imagethat/core/xfer"
)

// fake is an in-memory source. Missing paths wrap fs.ErrNotExist so that
// errcode.Code reports not_found.
type fake struct {
	mu    sync.Mutex
	files map[string][]byte
	dirs  map[string]bool
}

func newFake() *fake {
	return &fake{files: map[string][]byte{}, dirs: map[string]bool{"": true}}
}

func clean(p string) string { return strings.Trim(path.Clean("/"+p), "/") }

func notFound(p string) error { return fmt.Errorf("%s: %w", p, fs.ErrNotExist) }

func (f *fake) List(_ context.Context, p string) ([]source.Entry, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	p = clean(p)
	if !f.dirs[p] {
		return nil, notFound(p)
	}
	var out []source.Entry
	for fp, data := range f.files {
		if path.Dir("/"+fp) == "/"+p || (p == "" && !strings.Contains(fp, "/")) {
			kind, ct := source.Classify(fp)
			out = append(out, source.Entry{Name: path.Base(fp), Size: int64(len(data)), ModTime: time.Unix(1, 0), Kind: kind, ContentType: ct})
		}
	}
	for dp := range f.dirs {
		if dp != "" && (path.Dir("/"+dp) == "/"+p) {
			out = append(out, source.Entry{Name: path.Base(dp), Kind: source.KindDir})
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

func (f *fake) Open(_ context.Context, p string) (xfer.Source, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	data, ok := f.files[clean(p)]
	if !ok {
		return nil, notFound(p)
	}
	return &fakeFile{bytes.NewReader(data)}, nil
}

func (f *fake) Close() error { return nil }

type fakeFile struct{ *bytes.Reader }

func (fakeFile) Close() error { return nil }

// Seed makes the fake a sourcetest.Seeder, for sources without a Writer.
func (f *fake) Seed(p string, data []byte) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	p = clean(p)
	f.mkdirs(path.Dir("/" + p))
	f.files[p] = append([]byte(nil), data...)
	return nil
}

func (f *fake) mkdirs(dir string) {
	for d := clean(dir); d != ""; d = clean(path.Dir("/" + d)) {
		f.dirs[d] = true
	}
}

// writer adds the Writer capability to a fake.
type writer struct{ *fake }

func (w writer) Create(_ context.Context, p string) (io.WriteCloser, error) {
	p = clean(p)
	w.mu.Lock()
	w.mkdirs(path.Dir("/" + p))
	w.mu.Unlock()
	return &fakeWriter{w: w, p: p}, nil
}

type fakeWriter struct {
	w writer
	p string
	b bytes.Buffer
}

func (fw *fakeWriter) Write(b []byte) (int, error) { return fw.b.Write(b) }
func (fw *fakeWriter) Close() error {
	fw.w.mu.Lock()
	defer fw.w.mu.Unlock()
	fw.w.files[fw.p] = fw.b.Bytes()
	return nil
}

func (w writer) Mkdir(_ context.Context, p string) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.mkdirs(p)
	return nil
}

func (w writer) Delete(_ context.Context, p string) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	p = clean(p)
	if _, ok := w.files[p]; ok {
		delete(w.files, p)
		return nil
	}
	if w.dirs[p] {
		delete(w.dirs, p)
		return nil
	}
	return notFound(p)
}

func (w writer) Rename(_ context.Context, from, to string) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	from, to = clean(from), clean(to)
	data, ok := w.files[from]
	if !ok {
		return notFound(from)
	}
	w.mkdirs(path.Dir("/" + to))
	w.files[to] = data
	delete(w.files, from)
	return nil
}

func TestFakeContract(t *testing.T) {
	sourcetest.Run(t, func(t *testing.T) source.Source { return writer{newFake()} })
}

func TestFakeContractSeederOnly(t *testing.T) {
	sourcetest.Run(t, func(t *testing.T) source.Source { return newFake() })
}
