// Package transfer copies one file from a source to a destination, on any
// backend, and makes sure the copy is right.
//
// A copy retries and resumes through network trouble (package xfer), commits
// only a complete file, and then checks itself the way rsync does, but more
// strictly: the source's hash taken while copying, the source read again,
// and the destination read back must all agree. When they don't, the copy is
// removed and made once more; a second mismatch is an error and leaves
// nothing behind. A file already at the destination is skipped when sampled
// contents match (a re-run), and is otherwise a conflict that is left alone.
package transfer

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"hash"
	"io"
	"io/fs"
	"sync"

	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// Dest is a place a copy can write one file.
type Dest interface {
	// Put writes r to a new file at path. Nothing is visible at path unless
	// every byte arrived. An existing file gives an error matching
	// fs.ErrExist.
	Put(ctx context.Context, path string, r io.Reader) (int64, error)
	// Open reads the file at path back.
	Open(path string) xfer.Opener
	// Size is the size of the file at path, or an error matching
	// fs.ErrNotExist if there is none.
	Size(ctx context.Context, path string) (int64, error)
	// Remove deletes the file at path.
	Remove(ctx context.Context, path string) error
}

// Result is how a copy ended.
type Result struct {
	Size int64
	// Skipped means an identical file (by samples) was already there.
	Skipped bool
}

var (
	// ErrConflict means a different file is already at the destination.
	// It is left as it was.
	ErrConflict = errors.New("transfer: a different file is already there")
	// ErrMismatch means the copy read back differently from the source,
	// twice. Nothing is left at the destination.
	ErrMismatch = errors.New("transfer: the copy does not match the source")
)

// permanent are errors a copy must not retry, on top of xfer's own.
var permanent = append([]error{ErrConflict, ErrMismatch}, vault.PermanentErrors...)

// Copy copies the file that src opens to path in dst. See the package
// documentation for what it guarantees.
func Copy(ctx context.Context, dst Dest, path string, src xfer.Opener, opts xfer.Options) (Result, error) {
	opts.Permanent = append(append([]error(nil), opts.Permanent...), permanent...)
	if opts.Progress != nil {
		defer opts.Progress.SetPhase(xfer.PhaseCopy)
	}
	c := &copier{ctx: ctx, dst: dst, path: path, src: src, opts: opts}

	if _, err := dst.Size(ctx, path); err == nil {
		return c.existing()
	}
	for resend := 0; ; resend++ {
		res, err := c.copyOnce()
		if err != nil || res.Skipped {
			return res, err
		}
		ok, err := c.verify(res.Size)
		if err != nil {
			return Result{}, err
		}
		if ok {
			return res, nil
		}
		if err := dst.Remove(ctx, path); err != nil {
			return Result{}, fmt.Errorf("remove a copy that did not match: %w", err)
		}
		if resend == 1 {
			return Result{}, fmt.Errorf("%s: %w", path, ErrMismatch)
		}
		if opts.Progress != nil {
			opts.Progress.CountRetry()
			opts.Progress.SetPhase(xfer.PhaseCopy)
		}
	}
}

type copier struct {
	ctx  context.Context
	dst  Dest
	path string
	src  xfer.Opener
	opts xfer.Options

	// sum is the hash of the bytes the last complete attempt sent.
	sum [32]byte
}

// quiet is opts without progress, for reads the progress should not show.
func (c *copier) quiet() xfer.Options {
	o := c.opts
	o.Progress = nil
	return o
}

// existing decides about a file already at the destination: skipped if it
// looks like the source, a conflict otherwise.
func (c *copier) existing() (Result, error) {
	same, err := xfer.SamplesEqual(c.ctx, c.src, c.dst.Open(c.path), c.quiet())
	if err != nil {
		return Result{}, fmt.Errorf("compare with the file already there: %w", err)
	}
	if !same {
		return Result{}, fmt.Errorf("%s: %w", c.path, ErrConflict)
	}
	size, err := c.dst.Size(c.ctx, c.path)
	if err != nil {
		return Result{}, err
	}
	return Result{Size: size, Skipped: true}, nil
}

// copyOnce makes one complete copy, starting the file again after a write
// failure the way a resume cannot repair.
func (c *copier) copyOnce() (Result, error) {
	r := xfer.NewReader(c.ctx, c.src, c.opts)
	defer r.Close()
	size, err := r.Size()
	if err != nil {
		return Result{}, fmt.Errorf("open source: %w", err)
	}
	failures := 0
	// landed is the hash of an attempt that sent every byte and then failed,
	// in case its commit went through and only the answer was lost.
	var landed *[32]byte
	for {
		hr := &hashingReader{r: r, h: sha256.New()}
		written, err := c.dst.Put(c.ctx, c.path, hr)
		if err == nil {
			if written != size {
				_ = c.dst.Remove(c.ctx, c.path)
				return Result{}, fmt.Errorf("copy to %s: wrote %d of %d bytes: %w", c.path, written, size, xfer.ErrTruncated)
			}
			c.sum = hr.sum()
			return Result{Size: written}, nil
		}
		if errors.Is(err, fs.ErrExist) {
			if failures == 0 {
				// It appeared after the check at the start.
				return c.existing()
			}
			if landed != nil {
				got, _, herr := xfer.Hash(c.ctx, c.dst.Open(c.path), c.quiet())
				if herr == nil && got == *landed {
					c.sum = *landed
					return Result{Size: size}, nil
				}
			}
			return Result{}, fmt.Errorf("%s: %w", c.path, ErrConflict)
		}
		// The Reader has already spent its retries on a failure of its own.
		if hr.err != nil || !xfer.Retryable(err, c.opts.Permanent...) {
			return Result{}, err
		}
		if hr.done {
			sum := hr.sum()
			landed = &sum
		} else {
			landed = nil
		}
		if err := r.Restart(&failures, err); err != nil {
			return Result{}, err
		}
	}
}

// verify reads the source again and the destination back, and reports
// whether both match what the copy sent. A source whose size changed is
// xfer.ErrSourceChanged, with the copy removed. A cancel is returned as is
// and keeps the copy, which is whole.
func (c *copier) verify(size int64) (bool, error) {
	if c.opts.Progress != nil {
		c.opts.Progress.SetPhase(xfer.PhaseVerify)
	}
	var (
		wg             sync.WaitGroup
		srcSum, dstSum [32]byte
		srcSize        int64
		srcErr, dstErr error
	)
	wg.Add(2)
	go func() {
		defer wg.Done()
		srcSum, srcSize, srcErr = xfer.Hash(c.ctx, c.src, c.quiet())
	}()
	go func() {
		defer wg.Done()
		dstSum, _, dstErr = xfer.Hash(c.ctx, c.dst.Open(c.path), c.opts)
	}()
	wg.Wait()
	if err := c.ctx.Err(); err != nil {
		return false, err
	}
	if srcErr == nil && srcSize != size {
		srcErr = fmt.Errorf("%w: size %d, was %d", xfer.ErrSourceChanged, srcSize, size)
	}
	if errors.Is(srcErr, xfer.ErrSourceChanged) {
		_ = c.dst.Remove(c.ctx, c.path)
		return false, srcErr
	}
	if srcErr != nil {
		return false, fmt.Errorf("read the source again to check the copy: %w", srcErr)
	}
	if errors.Is(dstErr, vault.ErrCorrupt) || errors.Is(dstErr, xfer.ErrTruncated) {
		// Damage to the copy shows up as a block that fails to decrypt, or a
		// file shorter than it should be, rather than a different hash. It
		// is a mismatch all the same.
		return false, nil
	}
	if dstErr != nil {
		return false, fmt.Errorf("read the copy back to check it: %w", dstErr)
	}
	return srcSum == c.sum && dstSum == c.sum, nil
}

// hashingReader hashes what it passes on, and tells a read failure from a
// write failure once both have come back out of Put.
type hashingReader struct {
	r    io.Reader
	h    hash.Hash
	err  error
	done bool // reached the end of the source
}

func (w *hashingReader) Read(p []byte) (int, error) {
	n, err := w.r.Read(p)
	w.h.Write(p[:n])
	if errors.Is(err, io.EOF) {
		w.done = true
	} else if err != nil {
		w.err = err
	}
	return n, err
}

func (w *hashingReader) sum() (s [32]byte) {
	copy(s[:], w.h.Sum(nil))
	return s
}
