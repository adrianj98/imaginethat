package xfer

import (
	"bytes"
	"context"
	"crypto/sha256"
	"io"
	"sync/atomic"
)

// Phase is what a copy is doing, for progress displays.
type Phase int32

const (
	// PhaseCopy is moving the bytes.
	PhaseCopy Phase = iota
	// PhaseVerify is reading the source and the copy back to compare them.
	PhaseVerify
)

// phaseOf keeps Progress's phase. It lives here to keep xfer.go's Progress
// unchanged for existing readers.
type phaseOf struct{ v atomic.Int32 }

// SetPhase records what the copy is doing now.
func (p *Progress) SetPhase(ph Phase) { p.phase.v.Store(int32(ph)) }

// CountRetry counts a retry that happened outside a Reader, such as a file
// copied again after its check failed.
func (p *Progress) CountRetry() { p.retries.Add(1) }

// Phase reports what the copy is doing now.
func (p *Progress) Phase() Phase { return Phase(p.phase.v.Load()) }

// Hash streams the source through a retrying Reader and returns its SHA-256
// and size. opts.Progress, if set, counts the bytes.
func Hash(ctx context.Context, open Opener, opts Options) (sum [32]byte, size int64, err error) {
	r := NewReader(ctx, open, opts)
	defer r.Close()
	h := sha256.New()
	n, err := io.Copy(h, r)
	if err != nil {
		return sum, n, err
	}
	copy(sum[:], h.Sum(nil))
	return sum, n, nil
}

// SampleSize is the length of each sample SamplesEqual compares.
const SampleSize = 64 << 10

const samples = 8

// sampleOffsets are where SamplesEqual looks in a file of size bytes: the
// start, the end, and evenly spaced between. Only for files larger than
// samples*SampleSize; smaller ones are compared whole.
func sampleOffsets(size int64) []int64 {
	span := size - SampleSize
	offs := make([]int64, 0, samples)
	for i := int64(0); i < samples; i++ {
		off := i * span / (samples - 1)
		if len(offs) == 0 || off > offs[len(offs)-1] {
			offs = append(offs, off)
		}
	}
	return offs
}

// SamplesEqual reports whether a and b look like the same file, by comparing
// their sizes and SampleSize bytes at the start, the end and six places
// between. Files up to 8*SampleSize are compared whole. It is a quick check
// for "is this the file I copied before", not proof: a change that falls
// between samples goes unseen. Reads retry like a copy.
func SamplesEqual(ctx context.Context, a, b Opener, opts Options) (bool, error) {
	opts.Progress = nil
	ra, rb := NewReader(ctx, a, opts), NewReader(ctx, b, opts)
	defer ra.Close()
	defer rb.Close()
	sa, err := ra.Size()
	if err != nil {
		return false, err
	}
	sb, err := rb.Size()
	if err != nil {
		return false, err
	}
	if sa != sb {
		return false, nil
	}
	if sa <= samples*SampleSize {
		da, err := io.ReadAll(ra)
		if err != nil {
			return false, err
		}
		db, err := io.ReadAll(rb)
		if err != nil {
			return false, err
		}
		return bytes.Equal(da, db), nil
	}
	bufA, bufB := make([]byte, SampleSize), make([]byte, SampleSize)
	for _, off := range sampleOffsets(sa) {
		if err := readFullAt(ra, bufA, off); err != nil {
			return false, err
		}
		if err := readFullAt(rb, bufB, off); err != nil {
			return false, err
		}
		if !bytes.Equal(bufA, bufB) {
			return false, nil
		}
	}
	return true, nil
}

// readFullAt fills buf from off through the Reader, so the read retries and
// resumes like any other.
func readFullAt(r *Reader, buf []byte, off int64) error {
	r.SetOffset(off)
	_, err := io.ReadFull(r, buf)
	return err
}
