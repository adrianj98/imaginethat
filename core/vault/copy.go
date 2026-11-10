package vault

import (
	"context"
	"errors"
	"fmt"
	"io"
	stdfs "io/fs"

	"github.com/adrianm/imagethat/core/xfer"
)

// PermanentErrors are the vault errors a copy must not retry.
var PermanentErrors = []error{
	ErrNoConfig, ErrWrongPassword, ErrCrypto, ErrNotFound, ErrClosed,
	ErrReadOnlyBackend, ErrExists, ErrInvalidPath, ErrPermission,
}

// CopyIn copies the file that open yields into the vault at plainPath,
// encrypting as it streams. Reads that fail with a transient error are
// retried and resume where they stopped (see package xfer). A write that
// fails with a transient error starts the file again, since the destination
// has no use for the bytes before the failure. The ciphertext goes to a temp
// file and is renamed into place only once every byte has arrived, so a copy
// that fails or is cancelled leaves nothing at plainPath.
//
// Returns the number of plaintext bytes written.
func (s *Session) CopyIn(ctx context.Context, plainPath string, open xfer.Opener, opts xfer.Options) (int64, error) {
	opts.Permanent = append(append([]error(nil), opts.Permanent...), PermanentErrors...)
	r := xfer.NewReader(ctx, open, opts)
	defer r.Close()
	size, err := r.Size()
	if err != nil {
		return 0, fmt.Errorf("open source: %w", err)
	}
	failures := 0
	for {
		src := &watchedReader{r: r}
		written, err := s.Create(plainPath, src)
		if err == nil {
			// encryptStream ends at the first EOF; make sure that was the real end.
			if written != size {
				_ = s.Remove(plainPath)
				return written, fmt.Errorf("copy to %s: wrote %d of %d bytes: %w", plainPath, written, size, xfer.ErrTruncated)
			}
			return written, nil
		}
		// A commit whose reply was lost arrives here as "already exists".
		if failures > 0 && (errors.Is(err, ErrExists) || errors.Is(err, stdfs.ErrExist)) {
			if got, sizeErr := s.FileSize(plainPath); sizeErr == nil && got == size {
				return size, nil
			}
		}
		// The Reader has already spent its retries on a failure of its own.
		if src.err != nil || !xfer.Retryable(err, opts.Permanent...) {
			return written, err
		}
		if err := r.Restart(&failures, err); err != nil {
			return written, err
		}
	}
}

// watchedReader remembers a read failure, to tell it from a write failure
// once both have come back out of Create.
type watchedReader struct {
	r   io.Reader
	err error
}

func (w *watchedReader) Read(p []byte) (int, error) {
	n, err := w.r.Read(p)
	if err != nil && !errors.Is(err, io.EOF) {
		w.err = err
	}
	return n, err
}

// Opener returns an xfer.Opener over a plaintext file in this vault, for
// copying it somewhere else.
func (s *Session) Opener(plainPath string) xfer.Opener {
	return func() (xfer.Source, error) { return s.Open(plainPath) }
}

// RawOpener returns an xfer.Opener over one ciphertext file of a VFS.
func RawOpener(v VFS, cipherPath string) xfer.Opener {
	return func() (xfer.Source, error) {
		size, err := v.FileSize(cipherPath)
		if err != nil {
			return nil, err
		}
		return rawSource{v: v, path: cipherPath, size: size}, nil
	}
}

type rawSource struct {
	v    VFS
	path string
	size int64
}

func (r rawSource) ReadAt(p []byte, off int64) (int, error) { return r.v.ReadAt(r.path, off, p) }
func (r rawSource) Size() int64                             { return r.size }
func (r rawSource) Close() error                            { return nil }

// Cacher is an optional VFS capability for backends that can keep a local
// copy of remote ciphertext. Paths are ciphertext paths.
type Cacher interface {
	Cache(ctx context.Context, cipherPath string, opts xfer.Options) error
	IsCached(cipherPath string) bool
	Uncache(cipherPath string) error
}

// CacheFile makes a file readable without the network. A backend that keeps
// its own local copies (Cacher) fetches the ciphertext into them. Any other
// backend has the file's ciphertext read through once, which fills whatever
// cache the backend keeps behind its reads (the macOS app's Drive caches do
// this). Either way the reads retry and resume like a copy, and nothing
// decrypted is stored.
func (s *Session) CacheFile(ctx context.Context, plainPath string, opts xfer.Options) error {
	cipherPath, err := s.CipherPath(plainPath)
	if err != nil {
		return err
	}
	if cipherPath == "" {
		return fmt.Errorf("%w: is a directory", ErrInvalidPath)
	}
	opts.Permanent = append(append([]error(nil), opts.Permanent...), PermanentErrors...)
	if c, ok := s.fs.(Cacher); ok {
		return c.Cache(ctx, cipherPath, opts)
	}
	r := xfer.NewReader(ctx, RawOpener(s.fs, cipherPath), opts)
	defer r.Close()
	_, err = io.Copy(io.Discard, r)
	return err
}

// CanCache reports whether the backend keeps local copies. Without that,
// CacheFile only reads the file through and discards it.
func (s *Session) CanCache() bool {
	_, ok := s.fs.(Cacher)
	return ok
}

// IsCached reports whether a Cacher backend holds a local copy of the file.
// It is always false for other backends; they report their own caches.
func (s *Session) IsCached(plainPath string) bool {
	c, ok := s.fs.(Cacher)
	if !ok {
		return false
	}
	cipherPath, err := s.CipherPath(plainPath)
	return err == nil && cipherPath != "" && c.IsCached(cipherPath)
}

// Uncache drops a Cacher backend's local copy of the file, if there is one.
func (s *Session) Uncache(plainPath string) error {
	c, ok := s.fs.(Cacher)
	if !ok {
		return nil
	}
	cipherPath, err := s.CipherPath(plainPath)
	if err != nil {
		return err
	}
	return c.Uncache(cipherPath)
}

// CacheReporter is an optional capability of a Cacher backend whose disk
// cache holds parts of files (every network transport's read-through cache).
type CacheReporter interface {
	CachedFractions(cipherPath string) [][2]float64
}

// CachedFractions reports which parts of a file the backend's disk cache
// holds, as [start, end) fractions of its length; nil when it keeps none.
func (s *Session) CachedFractions(plainPath string) [][2]float64 {
	c, ok := s.fs.(CacheReporter)
	if !ok {
		return nil
	}
	cipherPath, err := s.CipherPath(plainPath)
	if err != nil || cipherPath == "" {
		return nil
	}
	return c.CachedFractions(cipherPath)
}

// prefetchChunk is the read size Prefetch walks a file with. The read-through
// cache fetches whole windows around a miss, so most chunks come off disk.
const prefetchChunk = 1 << 20

// Prefetch reads the first head and the last tail bytes of a file's
// ciphertext through the backend, so a backend with a read-through cache has
// them on disk before the file is opened: the start of a video, and the index
// many containers keep at the end. It is how a viewer prebuffers the next
// item, the same way on every network transport. Backends without a cache
// (local disk) are already local, so it does nothing there.
func (s *Session) Prefetch(ctx context.Context, plainPath string, head, tail int64) error {
	if _, ok := s.fs.(Cacher); !ok {
		return nil
	}
	cipherPath, err := s.CipherPath(plainPath)
	if err != nil {
		return err
	}
	if cipherPath == "" {
		return fmt.Errorf("%w: is a directory", ErrInvalidPath)
	}
	size, err := s.fs.FileSize(cipherPath)
	if err != nil {
		return err
	}
	read := func(from, to int64) error {
		buf := make([]byte, prefetchChunk)
		for off := from; off < to; off += prefetchChunk {
			if err := ctx.Err(); err != nil {
				return err
			}
			n := min(int64(prefetchChunk), to-off)
			if _, err := s.fs.ReadAt(cipherPath, off, buf[:n]); err != nil && !errors.Is(err, io.EOF) {
				return err
			}
		}
		return nil
	}
	headEnd := min(head, size)
	if err := read(0, headEnd); err != nil {
		return err
	}
	return read(max(headEnd, size-tail), size)
}
