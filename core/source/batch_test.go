package source_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/xfer"
)

// fixedType is a registered type whose Connect returns a ready-made source.
type fixedType struct {
	info source.TypeInfo
	src  source.Source
}

func (f *fixedType) Info() source.TypeInfo { return f.info }
func (f *fixedType) Fields() []source.Field {
	return []source.Field{{ID: "address", Label: "Address", Kind: source.FieldText, Required: true}}
}
func (f *fixedType) Connect(context.Context, source.Config, source.Host) (source.Source, error) {
	return f.src, nil
}

// addSource saves src in m as a new source and returns its ID.
func addSource(t *testing.T, m *source.Manager, src source.Source) string {
	t.Helper()
	id := fmt.Sprintf("batch-%d", typeSeq.Add(1))
	source.Register(&fixedType{
		info: source.TypeInfo{ID: id, Name: id, Icon: "ic", Section: source.SectionServers, Order: 960},
		src:  src,
	})
	sid, err := m.Add(context.Background(), id, map[string]string{"address": "x"})
	if err != nil {
		t.Fatal(err)
	}
	return sid
}

// hookSource calls hook before every read, with the path and offset.
type hookSource struct {
	*fake
	hook func(path string, off int64) error
}

func (h *hookSource) Open(ctx context.Context, p string) (xfer.Source, error) {
	s, err := h.fake.Open(ctx, p)
	if err != nil {
		return nil, err
	}
	return &hookFile{Source: s, path: p, hook: h.hook}, nil
}

type hookFile struct {
	xfer.Source
	path string
	hook func(path string, off int64) error
}

func (f *hookFile) ReadAt(b []byte, off int64) (int, error) {
	if f.hook != nil {
		if err := f.hook(f.path, off); err != nil {
			return 0, err
		}
	}
	return f.Source.ReadAt(b, off)
}

// abortWriter is a writer whose files can be aborted.
type abortWriter struct {
	writer
	aborts *atomic.Int32
}

func (a abortWriter) Create(ctx context.Context, p string) (io.WriteCloser, error) {
	w, err := a.writer.Create(ctx, p)
	if err != nil {
		return nil, err
	}
	return &abortableFile{fakeWriter: w.(*fakeWriter), aborts: a.aborts}, nil
}

type abortableFile struct {
	*fakeWriter
	aborts *atomic.Int32
	done   bool
}

func (w *abortableFile) Abort() error {
	w.aborts.Add(1)
	w.done = true
	return nil
}

func (w *abortableFile) Close() error {
	if w.done {
		return nil
	}
	w.done = true
	return w.fakeWriter.Close()
}

const big = 2 << 20 // two read chunks

func pattern(n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(i % 251)
	}
	return b
}

func (f *fake) names() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []string
	for p := range f.files {
		out = append(out, p)
	}
	return out
}

func (f *fake) content(p string) ([]byte, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	b, ok := f.files[p]
	return b, ok
}

func waitFinished(t *testing.T, m *source.Manager, id string) source.BatchStatus {
	t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		for _, b := range m.Batches() {
			if b.ID == id && b.Finished {
				return b
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("batch did not finish")
	return source.BatchStatus{}
}

func oneCopy(t *testing.T, m *source.Manager, from, fromPath, to, toPath string) source.BatchItemStatus {
	t.Helper()
	id, err := m.StartCopy([]source.CopyItem{{FromSource: from, FromPath: fromPath, ToSource: to, ToPath: toPath}})
	if err != nil {
		t.Fatal(err)
	}
	return waitFinished(t, m, id).Items[0]
}

func plainManager(t *testing.T) *source.Manager {
	m, _ := newManager(t, t.TempDir(), newMemHost())
	return m
}

func TestCopyAcrossSources(t *testing.T) {
	m := plainManager(t)
	dir := t.TempDir()
	data := pattern(300_000)
	if err := os.MkdirAll(filepath.Join(dir, "trip"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "trip", "a.bin"), data, 0o644); err != nil {
		t.Fatal(err)
	}
	from, err := m.Add(context.Background(), "folder", map[string]string{"path": dir})
	if err != nil {
		t.Fatal(err)
	}
	dest := writer{newFake()}
	to := addSource(t, m, dest)

	st := oneCopy(t, m, from, "trip/a.bin", to, "out/deep/a.bin")
	if st.State != source.ItemDone {
		t.Fatalf("state %s: %s", st.State, st.Error)
	}
	if st.Done != int64(len(data)) || st.Total != int64(len(data)) {
		t.Errorf("done %d total %d, want %d", st.Done, st.Total, len(data))
	}
	got, ok := dest.content("out/deep/a.bin")
	if !ok || !bytes.Equal(got, data) {
		t.Fatalf("destination has %d bytes (found %v)", len(got), ok)
	}
	if n := dest.names(); len(n) != 1 {
		t.Errorf("destination files: %v", n)
	}
}

func TestCopyEmitsCopiesEvents(t *testing.T) {
	var mu sync.Mutex
	var kinds []string
	var m *source.Manager
	m, err := source.NewManager(t.TempDir(), newMemHost(), func(e source.Event) {
		m.Batches() // would deadlock if emit ran under a lock
		mu.Lock()
		kinds = append(kinds, e.Kind)
		mu.Unlock()
	})
	if err != nil {
		t.Fatal(err)
	}
	src := newFake()
	src.Seed("a.bin", pattern(10))
	from, to := addSource(t, m, src), addSource(t, m, writer{newFake()})
	oneCopy(t, m, from, "a.bin", to, "a.bin")
	mu.Lock()
	defer mu.Unlock()
	n := 0
	for _, k := range kinds {
		if k == "copies" {
			n++
		}
	}
	if n < 3 {
		t.Errorf("got %d copies events, want at least queued, running and finished", n)
	}
}

func scanFor(t *testing.T, marker []byte, dirs ...string) (found []string) {
	t.Helper()
	for _, d := range dirs {
		filepath.WalkDir(d, func(p string, e fs.DirEntry, err error) error {
			if err != nil || e.IsDir() {
				return nil
			}
			if b, err := os.ReadFile(p); err == nil && bytes.Contains(b, marker) {
				found = append(found, p)
			}
			return nil
		})
	}
	return found
}

func TestCopyIntoVaultStreams(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("TMPDIR", tmp)
	m := plainManager(t)
	ctx := context.Background()
	marker := []byte("PLAINTEXT-MARKER-0123456789")
	data := bytes.Repeat(marker, big/len(marker))

	reached, gate := make(chan struct{}), make(chan struct{})
	var once sync.Once
	src := &hookSource{fake: newFake(), hook: func(_ string, off int64) error {
		if off >= 1<<20 {
			once.Do(func() { close(reached) })
			<-gate
		}
		return nil
	}}
	src.Seed("movie.bin", data)
	from := addSource(t, m, src)

	parent := vaultFolder(t)
	pid, err := m.Add(ctx, "folder", map[string]string{"path": parent})
	if err != nil {
		t.Fatal(err)
	}
	vid, err := m.UnlockVault(ctx, pid, "v", testPassword, false)
	if err != nil {
		t.Fatal(err)
	}

	id, err := m.StartCopy([]source.CopyItem{{FromSource: from, FromPath: "movie.bin", ToSource: vid, ToPath: "in/movie.bin"}})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-reached:
	case <-time.After(10 * time.Second):
		t.Fatal("copy never reached the second chunk")
	}
	if found := scanFor(t, marker, tmp, parent, os.TempDir()); len(found) > 0 {
		t.Errorf("plaintext on disk mid-copy: %v", found)
	}
	close(gate)
	st := waitFinished(t, m, id).Items[0]
	if st.State != source.ItemDone {
		t.Fatalf("state %s: %s", st.State, st.Error)
	}
	if found := scanFor(t, marker, tmp, parent); len(found) > 0 {
		t.Errorf("plaintext on disk after copy: %v", found)
	}
	vs, _ := m.Source(vid)
	f, err := vs.Open(ctx, "in/movie.bin")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	got, err := io.ReadAll(io.NewSectionReader(f, 0, f.Size()))
	if err != nil || !bytes.Equal(got, data) {
		t.Errorf("vault content differs (err %v, %d bytes)", err, len(got))
	}
}

func TestResumeAfterTransientError(t *testing.T) {
	m := plainManager(t)
	var failed atomic.Bool
	src := &hookSource{fake: newFake(), hook: func(_ string, off int64) error {
		if off >= 1<<20 && failed.CompareAndSwap(false, true) {
			return errors.New("connection reset by peer")
		}
		return nil
	}}
	data := pattern(big)
	src.Seed("a.bin", data)
	dest := writer{newFake()}
	st := oneCopy(t, m, addSource(t, m, src), "a.bin", addSource(t, m, dest), "a.bin")
	if st.State != source.ItemDone || st.Retries != 1 {
		t.Fatalf("state %s retries %d: %s", st.State, st.Retries, st.Error)
	}
	if got, _ := dest.content("a.bin"); !bytes.Equal(got, data) {
		t.Error("content differs after resume")
	}
}

func TestSkipSameSize(t *testing.T) {
	m := plainManager(t)
	src := newFake()
	src.Seed("a.bin", []byte("12345"))
	dest := writer{newFake()}
	dest.Seed("a.bin", []byte("abcde"))
	st := oneCopy(t, m, addSource(t, m, src), "a.bin", addSource(t, m, dest), "a.bin")
	if st.State != source.ItemSkipped {
		t.Fatalf("state %s: %s", st.State, st.Error)
	}
	if got, _ := dest.content("a.bin"); string(got) != "abcde" {
		t.Errorf("destination changed to %q", got)
	}
}

func TestFailDifferentSize(t *testing.T) {
	m := plainManager(t)
	src := newFake()
	src.Seed("a.bin", []byte("12345"))
	dest := writer{newFake()}
	dest.Seed("a.bin", []byte("abc"))
	st := oneCopy(t, m, addSource(t, m, src), "a.bin", addSource(t, m, dest), "a.bin")
	if st.State != source.ItemFailed || st.ErrorCode != errcode.Exists {
		t.Fatalf("state %s code %q: %s", st.State, st.ErrorCode, st.Error)
	}
	if got, _ := dest.content("a.bin"); string(got) != "abc" {
		t.Errorf("destination changed to %q", got)
	}
	if n := dest.names(); len(n) != 1 {
		t.Errorf("destination files: %v", n)
	}
}

func TestCancelLeavesNoPartial(t *testing.T) {
	for _, tc := range []struct {
		name   string
		dest   func(aborts *atomic.Int32) (source.Source, *fake)
		aborts int32
	}{
		{"without Abort", func(*atomic.Int32) (source.Source, *fake) { w := writer{newFake()}; return w, w.fake }, 0},
		{"with Abort", func(a *atomic.Int32) (source.Source, *fake) {
			w := abortWriter{writer{newFake()}, a}
			return w, w.fake
		}, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := plainManager(t)
			reached, gate := make(chan struct{}), make(chan struct{})
			var once sync.Once
			src := &hookSource{fake: newFake(), hook: func(_ string, off int64) error {
				if off >= 1<<20 {
					once.Do(func() { close(reached) })
					<-gate
				}
				return nil
			}}
			src.Seed("a.bin", pattern(big))
			var aborts atomic.Int32
			destSrc, destFake := tc.dest(&aborts)
			id, err := m.StartCopy([]source.CopyItem{
				{FromSource: addSource(t, m, src), FromPath: "a.bin", ToSource: addSource(t, m, destSrc), ToPath: "a.bin"},
				{FromSource: "src-none", FromPath: "never", ToSource: "src-none", ToPath: "never"},
			})
			if err != nil {
				t.Fatal(err)
			}
			<-reached
			m.CancelBatch(id)
			close(gate)
			b := waitFinished(t, m, id)
			for i, it := range b.Items {
				if it.State != source.ItemCancelled {
					t.Errorf("item %d: %s (%s)", i, it.State, it.Error)
				}
			}
			if n := destFake.names(); len(n) != 0 {
				t.Errorf("files left behind: %v", n)
			}
			if got := aborts.Load(); got != tc.aborts {
				t.Errorf("aborts = %d, want %d", got, tc.aborts)
			}
		})
	}
}

func TestRetryFailedRunsOnlyFailed(t *testing.T) {
	m := plainManager(t)
	var okReads atomic.Int32
	src := &hookSource{fake: newFake(), hook: func(p string, _ int64) error {
		if p == "ok.bin" {
			okReads.Add(1)
		}
		return nil
	}}
	src.Seed("ok.bin", []byte("fine"))
	dest := writer{newFake()}
	from, to := addSource(t, m, src), addSource(t, m, dest)
	id, err := m.StartCopy([]source.CopyItem{
		{FromSource: from, FromPath: "ok.bin", ToSource: to, ToPath: "ok.bin"},
		{FromSource: from, FromPath: "late.bin", ToSource: to, ToPath: "late.bin"},
	})
	if err != nil {
		t.Fatal(err)
	}
	b := waitFinished(t, m, id)
	if b.Items[0].State != source.ItemDone || b.Items[1].State != source.ItemFailed || b.Items[1].ErrorCode != errcode.NotFound {
		t.Fatalf("first run: %+v", b.Items)
	}
	reads := okReads.Load()

	src.Seed("late.bin", []byte("now here"))
	if err := m.RetryFailed(id); err != nil {
		t.Fatal(err)
	}
	b = waitFinished(t, m, id)
	if b.Items[1].State != source.ItemDone || b.Items[1].Error != "" {
		t.Fatalf("retry: %+v", b.Items[1])
	}
	if okReads.Load() != reads {
		t.Error("RetryFailed copied the finished file again")
	}
	if got, _ := dest.content("late.bin"); string(got) != "now here" {
		t.Errorf("late.bin = %q", got)
	}
	if err := m.RetryFailed("batch-nope"); err == nil {
		t.Error("RetryFailed of an unknown batch succeeded")
	}
}

func TestRemoveSourceDuringCopy(t *testing.T) {
	defer source.SetRemoveWait(200 * time.Millisecond)()
	m := plainManager(t)
	reached, gate := make(chan struct{}), make(chan struct{})
	var once sync.Once
	// The read ignores its context, as a source stuck in a blocked call does.
	src := &hookSource{fake: newFake(), hook: func(_ string, off int64) error {
		if off >= 1<<20 {
			once.Do(func() { close(reached) })
			<-gate
		}
		return nil
	}}
	src.Seed("a.bin", pattern(big))
	dest := writer{newFake()}
	from := addSource(t, m, src)
	to := addSource(t, m, dest)
	id, err := m.StartCopy([]source.CopyItem{
		{FromSource: from, FromPath: "a.bin", ToSource: to, ToPath: "a.bin"},
		{FromSource: from, FromPath: "a.bin", ToSource: to, ToPath: "b.bin"}, // still queued
	})
	if err != nil {
		t.Fatal(err)
	}
	<-reached

	removed := make(chan error, 1)
	go func() { removed <- m.Remove(context.Background(), from) }()
	select {
	case err := <-removed:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Remove deadlocked on a blocked read")
	}
	close(gate)
	for i, st := range waitFinished(t, m, id).Items {
		if st.State != source.ItemCancelled {
			t.Errorf("item %d: state %s: %s", i, st.State, st.Error)
		}
	}
	if n := dest.names(); len(n) != 0 {
		t.Errorf("files left behind: %v", n)
	}
}

func TestStartCopyNeedsItems(t *testing.T) {
	if _, err := plainManager(t).StartCopy(nil); err == nil || strings.TrimSpace(err.Error()) == "" {
		t.Errorf("StartCopy(nil) = %v", err)
	}
}

// watchDisk polls dirs for marker while a copy runs. stop returns what it saw.
func watchDisk(t *testing.T, marker []byte, dirs ...string) (stop func() []string) {
	quit, done := make(chan struct{}), make(chan []string, 1)
	go func() {
		var seen []string
		for {
			select {
			case <-quit:
				done <- seen
				return
			case <-time.After(2 * time.Millisecond):
				seen = append(seen, scanFor(t, marker, dirs...)...)
			}
		}
	}()
	return func() []string { close(quit); return <-done }
}

func unlockedVault(t *testing.T, m *source.Manager, content map[string][]byte) (vid, dir string) {
	t.Helper()
	ctx := context.Background()
	dir = vaultFolder(t)
	pid, err := m.Add(ctx, "folder", map[string]string{"path": dir})
	if err != nil {
		t.Fatal(err)
	}
	vid, err = m.UnlockVault(ctx, pid, "v", testPassword, false)
	if err != nil {
		t.Fatal(err)
	}
	vs, _ := m.Source(vid)
	for p, data := range content {
		w, err := vs.(source.Writer).Create(ctx, p)
		if err != nil {
			t.Fatal(err)
		}
		w.Write(data)
		if err := w.Close(); err != nil {
			t.Fatal(err)
		}
	}
	return vid, dir
}

func TestCopyOutOfVaultKeepsPlaintextInMemory(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("TMPDIR", tmp)
	m, mdir := func() (*source.Manager, string) {
		d := t.TempDir()
		mm, _ := newManager(t, d, newMemHost())
		return mm, d
	}()
	marker := []byte("OUTBOUND-MARKER-0123456789")
	data := bytes.Repeat(marker, 4<<20/len(marker))
	vid, vdir := unlockedVault(t, m, map[string][]byte{"a.bin": data})

	// Into a plain destination: the marker may appear there and nowhere else.
	out := t.TempDir()
	to, err := m.Add(context.Background(), "folder", map[string]string{"path": out})
	if err != nil {
		t.Fatal(err)
	}
	stop := watchDisk(t, marker, tmp, vdir, mdir)
	st := oneCopy(t, m, vid, "a.bin", to, "a.bin")
	if seen := stop(); len(seen) > 0 {
		t.Errorf("plaintext outside the destination mid-copy: %v", seen)
	}
	if st.State != source.ItemDone {
		t.Fatalf("state %s: %s", st.State, st.Error)
	}
	if got := scanFor(t, marker, tmp, vdir, mdir); len(got) > 0 {
		t.Errorf("plaintext left in temp or vault folders: %v", got)
	}
	if got := scanFor(t, marker, out); len(got) != 1 || filepath.Base(got[0]) != "a.bin" {
		t.Errorf("plaintext in destination folder: %v, want only a.bin", got)
	}
}

func TestCopyBetweenVaultsKeepsPlaintextInMemory(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("TMPDIR", tmp)
	d := t.TempDir()
	m, _ := newManager(t, d, newMemHost())
	marker := []byte("VAULT2VAULT-MARKER-0123456789")
	data := bytes.Repeat(marker, 4<<20/len(marker))
	from, fdir := unlockedVault(t, m, map[string][]byte{"a.bin": data})
	to, tdir := unlockedVault(t, m, nil)

	stop := watchDisk(t, marker, tmp, fdir, tdir, d)
	st := oneCopy(t, m, from, "a.bin", to, "copy/a.bin")
	if seen := stop(); len(seen) > 0 {
		t.Errorf("plaintext on disk mid-copy: %v", seen)
	}
	if st.State != source.ItemDone {
		t.Fatalf("state %s: %s", st.State, st.Error)
	}
	if got := scanFor(t, marker, tmp, fdir, tdir, d); len(got) > 0 {
		t.Errorf("plaintext on disk after copy: %v", got)
	}
	vs, _ := m.Source(to)
	f, err := vs.Open(context.Background(), "copy/a.bin")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if got, _ := io.ReadAll(io.NewSectionReader(f, 0, f.Size())); !bytes.Equal(got, data) {
		t.Error("copied vault content differs")
	}
}

// localPath is p as the local source names it: absolute, without the slash.
func localPath(p string) string { return strings.TrimPrefix(filepath.ToSlash(p), "/") }

func TestCopyFromLocalIntoFolder(t *testing.T) {
	m := plainManager(t)
	ctx := context.Background()
	in := filepath.Join(t.TempDir(), "photo.jpg")
	data := pattern(big)
	if err := os.WriteFile(in, data, 0o644); err != nil {
		t.Fatal(err)
	}
	out := t.TempDir()
	to, err := m.Add(ctx, "folder", map[string]string{"path": out})
	if err != nil {
		t.Fatal(err)
	}
	st := oneCopy(t, m, source.LocalID, localPath(in), to, "sub/photo.jpg")
	if st.State != source.ItemDone {
		t.Fatalf("state %s: %s", st.State, st.Error)
	}
	if got, err := os.ReadFile(filepath.Join(out, "sub", "photo.jpg")); err != nil || !bytes.Equal(got, data) {
		t.Errorf("copied file differs (err %v, %d bytes)", err, len(got))
	}
	for _, r := range m.Rows() {
		if r.SourceID == source.LocalID {
			t.Error("the local source is listed in Rows")
		}
	}
}

func TestCopyFromLocalIntoVault(t *testing.T) {
	m := plainManager(t)
	in := filepath.Join(t.TempDir(), "clip.mov")
	data := pattern(big)
	if err := os.WriteFile(in, data, 0o644); err != nil {
		t.Fatal(err)
	}
	vid, dir := unlockedVault(t, m, nil)
	st := oneCopy(t, m, source.LocalID, localPath(in), vid, "clip.mov")
	if st.State != source.ItemDone {
		t.Fatalf("state %s: %s", st.State, st.Error)
	}
	vs, _ := m.Source(vid)
	f, err := vs.Open(context.Background(), "clip.mov")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	got, err := io.ReadAll(io.NewSectionReader(f, 0, f.Size()))
	if err != nil || !bytes.Equal(got, data) {
		t.Errorf("vault content differs (err %v, %d bytes)", err, len(got))
	}
	if found := scanFor(t, data[:64], dir); len(found) > 0 {
		t.Errorf("plaintext in the vault folder: %v", found)
	}
}

func TestLocalSourceIsCopyOnly(t *testing.T) {
	m := plainManager(t)
	ctx := context.Background()
	if _, err := m.Open(ctx, source.LocalID); err == nil {
		t.Error("Open accepted the local source")
	}
	if _, err := m.List(ctx, source.LocalID, ""); err == nil {
		t.Error("List accepted the local source")
	}
	if err := m.Remove(ctx, source.LocalID); err == nil {
		t.Error("Remove accepted the local source")
	}

	dir := t.TempDir()
	in := filepath.Join(dir, "a.jpg")
	os.WriteFile(in, []byte("abc"), 0o644)
	st := oneCopy(t, m, source.LocalID, localPath(in), source.LocalID, localPath(filepath.Join(dir, "b.jpg")))
	if st.State != source.ItemFailed {
		t.Errorf("a copy into the local source ended %s", st.State)
	}
	if _, err := os.Stat(filepath.Join(dir, "b.jpg")); err == nil {
		t.Error("a copy wrote through the local source")
	}

	to := addSource(t, m, writer{newFake()})
	st = oneCopy(t, m, source.LocalID, localPath(dir)+"/../"+filepath.Base(dir)+"/a.jpg", to, "a.jpg")
	if st.State != source.ItemFailed || st.ErrorCode != errcode.InvalidPath {
		t.Errorf("a path with .. ended %s (%s): %s", st.State, st.ErrorCode, st.Error)
	}
}

func TestClearFinished(t *testing.T) {
	m := plainManager(t)
	src := newFake()
	src.Seed("a.bin", []byte("a"))
	from, to := addSource(t, m, src), addSource(t, m, writer{newFake()})
	done, err := m.StartCopy([]source.CopyItem{{FromSource: from, FromPath: "a.bin", ToSource: to, ToPath: "a.bin"}})
	if err != nil {
		t.Fatal(err)
	}
	waitFinished(t, m, done)

	reached, gate := make(chan struct{}), make(chan struct{})
	var once sync.Once
	slow := &hookSource{fake: newFake(), hook: func(string, int64) error {
		once.Do(func() { close(reached) })
		<-gate
		return nil
	}}
	slow.Seed("b.bin", []byte("b"))
	running, err := m.StartCopy([]source.CopyItem{{FromSource: addSource(t, m, slow), FromPath: "b.bin", ToSource: to, ToPath: "b.bin"}})
	if err != nil {
		t.Fatal(err)
	}
	<-reached
	m.ClearFinished()
	close(gate)
	var ids []string
	for _, b := range m.Batches() {
		ids = append(ids, b.ID)
	}
	if len(ids) != 1 || ids[0] != running {
		t.Errorf("after ClearFinished: %v, want only %s", ids, running)
	}
	waitFinished(t, m, running)
}
