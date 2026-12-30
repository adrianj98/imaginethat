// Package cachefs is the cache layer between the vault engine and a network
// transport. Every transport that reaches files over a network (an
// imagethat-web server, an SMB or NFS mount) is wrapped the same way: what is
// read is kept on disk in the shared read-through cache (cache.Through over
// one cache.Ranges store, which the Drive transport uses too), Cache File pins
// a whole file, and what is held stays readable when the network is not.
//
// A transport only says how to name a file and how to tell its versions
// apart (Source.Stat); the rest is here.
package cachefs

import (
	"context"
	"errors"
	"io"
	"io/fs"
	"sync"
	"time"

	"github.com/adrianm/imagethat/core/cache"
	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// Source is a transport as the cache layer needs it: plain reads, plus Stat.
type Source interface {
	vault.VFS
	// Stat asks the transport for a file's current version tag and size. The
	// tag must change whenever the contents do. It is called when a file is
	// opened (FileSize), never per read.
	Stat(path string) (version string, size int64, err error)
}

// FS is a Source behind the read-through cache.
type FS struct {
	src   Source
	cache *cache.Through
	// prefix keys entries by transport and vault, so one store serves all.
	prefix string
	// fatal are Stat errors that must reach the caller even when the file
	// is held (a pinned certificate that no longer matches, a locked vault);
	// other errors mean "unreachable", and what is held is used instead.
	fatal []error

	mu    sync.Mutex
	metas map[string]cache.Meta // by ciphertext path, as of the last FileSize
	// checks are the version checks under way, by path.
	checks map[string]*check
	// stale paths were found changed after what is held had been handed out;
	// their next opening waits for the transport.
	stale map[string]bool
}

// check is one Stat; done closes when it is over and the rest is set.
type check struct {
	done chan struct{}
	size int64
	err  error
	// late is set when an opening went ahead without the answer, with held.
	late bool
	held cache.Meta
	// answered is set once the transport has replied in time.
	answered bool
}

// checkWait is how long opening a file held whole waits to hear whether it
// changed. On a busy link the answer can take seconds, for a file that is
// right here.
const checkWait = 150 * time.Millisecond

// alwaysCheck is the size up to which a file is never opened unchecked:
// labels and saved edits are read, changed and written back, and an old copy
// would undo another device's changes.
const alwaysCheck = 256 << 10

var (
	_ vault.VFS           = (*FS)(nil)
	_ vault.Cacher        = (*FS)(nil)
	_ vault.CacheReporter = (*FS)(nil)
	_ vault.Prioritizer   = (*FS)(nil)
)

// New wraps src. ranges is the shared store (nil: reads go straight to src).
func New(src Source, ranges *cache.Ranges, prefix string, fatal ...error) *FS {
	return &FS{src: src, cache: cache.NewThrough(ranges), prefix: prefix, fatal: fatal, metas: make(map[string]cache.Meta),
		checks: make(map[string]*check), stale: make(map[string]bool)}
}

func (f *FS) key(path string) string { return f.prefix + path }

// FileSize asks the transport for the file's version and size, so a file
// changed elsewhere is not served from what is held for an older version. For
// a file held whole it waits only checkWait: a change found after that shows
// the next time the file is opened.
func (f *FS) FileSize(path string) (int64, error) {
	held, ok := f.held(path)
	quick := ok && held.Size > alwaysCheck && f.cache.Complete(held)

	f.mu.Lock()
	quick = quick && !f.stale[path]
	c := f.checks[path]
	if c == nil || !quick {
		c = &check{done: make(chan struct{})}
		if quick {
			f.checks[path] = c
		}
		f.mu.Unlock()
		if !quick {
			f.run(path, c)
			return c.size, c.err
		}
		go f.run(path, c)
	} else {
		f.mu.Unlock()
	}

	timer := time.NewTimer(checkWait)
	defer timer.Stop()
	select {
	case <-c.done:
		return c.size, c.err
	case <-timer.C:
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	select {
	case <-c.done:
		return c.size, c.err
	default:
	}
	if f.checks[path] != c || c.answered {
		// Written or removed here meanwhile, or the answer is just in.
		f.mu.Unlock()
		<-c.done
		f.mu.Lock()
		return c.size, c.err
	}
	c.late, c.held = true, held
	f.metas[path] = held
	return held.Size, nil
}

// run does the check c and records what it finds.
func (f *FS) run(path string, c *check) {
	version, size, err := f.src.Stat(path)
	f.mu.Lock()
	if c.late {
		// Someone is reading the held copy: leave it to them until the next
		// opening. A check overtaken by a write here says nothing any more.
		if f.checks[path] == c {
			delete(f.checks, path)
			if errors.Is(err, fs.ErrNotExist) || f.isFatal(err) || (err == nil && version != c.held.Version) {
				f.stale[path] = true
			}
		}
		c.size, c.err = size, err
		close(c.done)
		f.mu.Unlock()
		return
	}
	c.answered = true
	f.mu.Unlock()
	size, err = f.checked(path, version, size, err)
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.checks[path] == c {
		delete(f.checks, path)
	}
	c.size, c.err = size, err
	close(c.done)
}

func (f *FS) isFatal(err error) bool {
	for _, e := range f.fatal {
		if errors.Is(err, e) {
			return true
		}
	}
	return false
}

// checked takes in the transport's answer about path.
func (f *FS) checked(path, version string, size int64, err error) (int64, error) {
	if err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			f.forget(path)
			return 0, err
		}
		if f.isFatal(err) {
			return 0, err
		}
		// Offline, timed out, or the transport is failing: use what is held.
		if m, ok := f.held(path); ok {
			return m.Size, nil
		}
		return 0, err
	}
	m := cache.Meta{Key: f.key(path), Version: version, Size: size}
	f.mu.Lock()
	f.metas[path] = m
	delete(f.stale, path)
	f.mu.Unlock()
	return size, nil
}

// meta is path's cache identity: the one FileSize saw, else a fresh FileSize,
// else (offline) what the store last held for it.
func (f *FS) meta(path string) (cache.Meta, error) {
	f.mu.Lock()
	m, ok := f.metas[path]
	f.mu.Unlock()
	if ok {
		return m, nil
	}
	if _, err := f.FileSize(path); err != nil {
		return cache.Meta{}, err
	}
	f.mu.Lock()
	m, ok = f.metas[path]
	f.mu.Unlock()
	if ok {
		return m, nil
	}
	if m, ok := f.held(path); ok {
		return m, nil
	}
	return cache.Meta{}, fs.ErrNotExist
}

// held is the identity of what the store holds for path, without asking the
// transport.
func (f *FS) held(path string) (cache.Meta, bool) {
	if f.cache.Ranges == nil {
		return cache.Meta{}, false
	}
	key := f.key(path)
	version, total, ok := f.cache.Ranges.Stored(key)
	return cache.Meta{Key: key, Version: version, Size: total}, ok
}

// forget drops path's version and everything held for it.
func (f *FS) forget(path string) {
	f.mu.Lock()
	delete(f.metas, path)
	delete(f.checks, path)
	delete(f.stale, path)
	f.mu.Unlock()
	f.cache.Drop(f.key(path))
}

// ReadAt serves a range from the read-through cache.
func (f *FS) ReadAt(path string, off int64, buf []byte) (int, error) {
	m, err := f.meta(path)
	if err != nil {
		return f.src.ReadAt(path, off, buf)
	}
	return f.cache.ReadAt(m, off, buf, f.fetch(path))
}

func (f *FS) fetch(path string) cache.Fetch {
	return func(ctx context.Context, off, n int64) ([]byte, error) {
		data := make([]byte, n)
		var k int
		var err error
		if c, ok := f.src.(contextReader); ok {
			k, err = c.ReadAtContext(ctx, path, off, data)
		} else {
			k, err = f.src.ReadAt(path, off, data)
		}
		if k > 0 && (err == nil || errors.Is(err, io.EOF)) {
			return data[:k], nil
		}
		return nil, err
	}
}

// contextReader is a Source whose reads can be cancelled, so they make way at
// once for the file on screen.
type contextReader interface {
	ReadAtContext(ctx context.Context, path string, off int64, buf []byte) (int, error)
}

// Focus gives path's reads priority over every other file's.
func (f *FS) Focus(path string) error {
	cache.SetFocus(f.key(path))
	return nil
}

// CachePiece stores the window at position (0...1) of path.
func (f *FS) CachePiece(path string, position float64) error {
	m, err := f.meta(path)
	if err != nil {
		return err
	}
	return f.cache.Fill(m, m.Offset(position), f.fetch(path))
}

func (f *FS) ReadDir(path string) ([]vault.DirEntry, error) { return f.src.ReadDir(path) }

func (f *FS) ReadFile(path string) ([]byte, error) { return f.src.ReadFile(path) }

// Cache reads the whole file through into the cache and pins it, so it opens
// without the network and is not evicted.
func (f *FS) Cache(ctx context.Context, path string, opts xfer.Options) error {
	if f.cache.Ranges == nil {
		return cache.ErrNoCache
	}
	r := xfer.NewReader(ctx, vault.RawOpener(f, path), opts)
	defer r.Close()
	// Opening runs FileSize, with retries: that checks the file against the
	// transport and records its version.
	if _, err := r.Size(); err != nil {
		return err
	}
	m, err := f.meta(path)
	if err != nil {
		return err
	}
	return f.cache.Pin(m, func() error {
		_, err := io.Copy(io.Discard, r)
		return err
	})
}

// IsCached reports whether path is held whole on disk. It does not ask the
// transport whether that copy is current; FileSize does that on open.
func (f *FS) IsCached(path string) bool {
	m, ok := f.held(path)
	return ok && f.cache.Complete(m)
}

// Uncache drops everything held for path.
func (f *FS) Uncache(path string) error {
	f.forget(path)
	return nil
}

// CachedFractions reports which parts of path are on disk, for a video
// scrubber's "cached" strip.
func (f *FS) CachedFractions(path string) [][2]float64 {
	m, ok := f.held(path)
	if !ok {
		return nil
	}
	return f.cache.Fractions(m)
}

// WriteFS is FS over a writable transport. Writes go straight through, and
// drop what is held for the paths they touch.
type WriteFS struct {
	*FS
	w vault.WriteVFS
}

var _ vault.WriteVFS = (*WriteFS)(nil)

// NewWrite wraps a writable src (see New).
func NewWrite(src interface {
	Source
	vault.WriteVFS
}, ranges *cache.Ranges, prefix string, fatal ...error) *WriteFS {
	return &WriteFS{FS: New(src, ranges, prefix, fatal...), w: src}
}

func (f *WriteFS) Mkdir(path string) error { return f.w.Mkdir(path) }

func (f *WriteFS) Remove(path string) error {
	f.forget(path)
	return f.w.Remove(path)
}

func (f *WriteFS) RemoveAll(path string) error {
	// Children are keyed by their own paths; they are dropped when next
	// opened (their Stat fails) or evicted.
	f.forget(path)
	return f.w.RemoveAll(path)
}

func (f *WriteFS) Rename(oldPath, newPath string) error {
	f.forget(oldPath)
	f.forget(newPath)
	return f.w.Rename(oldPath, newPath)
}

func (f *WriteFS) WriteFile(path string, data []byte) error {
	f.forget(path)
	return f.w.WriteFile(path, data)
}

func (f *WriteFS) CreateTemp(dir, pattern string) (io.WriteCloser, string, error) {
	return f.w.CreateTemp(dir, pattern)
}

// CreateTempContext passes a copy's context on to a backend that can stop a
// blocked upload (vault.ContextTempCreator).
func (f *WriteFS) CreateTempContext(ctx context.Context, dir, pattern string) (io.WriteCloser, string, error) {
	if c, ok := f.w.(vault.ContextTempCreator); ok {
		return c.CreateTempContext(ctx, dir, pattern)
	}
	return f.w.CreateTemp(dir, pattern)
}

func (f *WriteFS) Exists(path string) bool { return f.w.Exists(path) }
