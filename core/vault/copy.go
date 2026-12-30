package vault

import (
	"context"
	"errors"
	"fmt"
	"io"

	"github.com/adrianm/imagethat/core/xfer"
)

// PermanentErrors are the vault errors a copy must not retry. Copies
// themselves live in package transfer.
var PermanentErrors = []error{
	ErrNoConfig, ErrWrongPassword, ErrCrypto, ErrNotFound, ErrClosed,
	ErrReadOnlyBackend, ErrExists, ErrInvalidPath, ErrPermission, ErrCorrupt,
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

// Prioritizer is an optional VFS capability of network backends: the file on
// screen is fetched before anything else. Paths are ciphertext paths.
type Prioritizer interface {
	Focus(cipherPath string) error
	CachePiece(cipherPath string, position float64) error
}

// Focus gives a file's reads priority over all others on the network. It
// reports false when the file does not come over the network.
func (s *Session) Focus(plainPath string) (bool, error) {
	p, ok := s.fs.(Prioritizer)
	if !ok {
		return false, nil
	}
	cipherPath, err := s.CipherPath(plainPath)
	if err != nil {
		return false, err
	}
	return true, p.Focus(cipherPath)
}

// CachePiece stores the piece of a file at position (0...1) in the network
// cache, waiting for whatever the file on screen needs. A no-op for local
// vaults. Blocks on the network.
func (s *Session) CachePiece(plainPath string, position float64) error {
	p, ok := s.fs.(Prioritizer)
	if !ok {
		return nil
	}
	cipherPath, err := s.CipherPath(plainPath)
	if err != nil {
		return err
	}
	return p.CachePiece(cipherPath, position)
}
