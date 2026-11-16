package xfer

import (
	"context"
	"crypto/sha256"
	"math/rand/v2"
	"strconv"
	"testing"
)

// memSource is a Source over a byte slice that can fail every nth read.
type memSource struct {
	data      []byte
	failEvery int
	reads     *int
}

func (m memSource) Size() int64  { return int64(len(m.data)) }
func (m memSource) Close() error { return nil }
func (m memSource) ReadAt(p []byte, off int64) (int, error) {
	if m.reads != nil {
		*m.reads++
		if m.failEvery > 0 && *m.reads%m.failEvery == 0 {
			return 0, errBlip
		}
	}
	if off >= int64(len(m.data)) {
		return 0, nil
	}
	return copy(p, m.data[off:]), nil
}

type blipErr struct{}

func (blipErr) Error() string { return "blip" }

var errBlip error = blipErr{}

func mem(data []byte) Opener {
	return func() (Source, error) { return memSource{data: data}, nil }
}

func randomBytes(n int, seed uint64) []byte {
	r := rand.New(rand.NewPCG(seed, 9))
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(r.Uint32())
	}
	return b
}

func TestHashMatchesSHA256(t *testing.T) {
	for _, n := range []int{0, 1, 1<<20 + 7} {
		data := randomBytes(n, 1)
		sum, size, err := Hash(context.Background(), mem(data), fastOpts())
		if err != nil {
			t.Fatalf("size %d: %v", n, err)
		}
		if sum != sha256.Sum256(data) || size != int64(n) {
			t.Errorf("size %d: hash or size wrong (size %d)", n, size)
		}
	}
}

func TestHashRetriesThroughBlips(t *testing.T) {
	data := randomBytes(3<<20, 2)
	reads := 0
	open := func() (Source, error) { return memSource{data: data, failEvery: 3, reads: &reads}, nil }
	opts := fastOpts()
	opts.ChunkSize = 256 << 10
	sum, _, err := Hash(context.Background(), open, opts)
	if err != nil {
		t.Fatal(err)
	}
	if sum != sha256.Sum256(data) {
		t.Error("hash wrong after retries")
	}
}

func TestSamplesEqual(t *testing.T) {
	ctx := context.Background()
	const size = 2<<20 + 333
	base := randomBytes(size, 3)
	changed := func(off int64) []byte {
		c := append([]byte(nil), base...)
		c[off] ^= 0xff
		return c
	}
	eq := func(a, b []byte) bool {
		t.Helper()
		ok, err := SamplesEqual(ctx, mem(a), mem(b), fastOpts())
		if err != nil {
			t.Fatal(err)
		}
		return ok
	}

	if !eq(base, append([]byte(nil), base...)) {
		t.Error("equal files compare unequal")
	}
	for i, off := range sampleOffsets(size) {
		for _, at := range []int64{off, off + SampleSize - 1} {
			if eq(base, changed(at)) {
				t.Errorf("sample %d: a change at byte %d went unseen", i, at)
			}
		}
	}
	// Between the first two samples nothing is read: the known limit.
	if gap := sampleOffsets(size)[1]; gap > SampleSize {
		if !eq(base, changed(SampleSize+(gap-SampleSize)/2)) {
			t.Error("a change outside every sample was seen; the test's idea of the offsets is wrong")
		}
	}
	if eq(base, base[:size-1]) {
		t.Error("different sizes compare equal")
	}
	if !eq(nil, []byte{}) {
		t.Error("two empty files compare unequal")
	}
	small := randomBytes(8*SampleSize, 4)
	for _, off := range []int64{0, 3 * SampleSize, 8*SampleSize - 1} {
		c := append([]byte(nil), small...)
		c[off] ^= 1
		if eq(small, c) {
			t.Errorf("small file: a change at %d went unseen; small files are compared whole", off)
		}
	}
}

func TestSampleOffsetsCoverTheEnds(t *testing.T) {
	for _, size := range []int64{8*SampleSize + 1, 1 << 30} {
		offs := sampleOffsets(size)
		if len(offs) != 8 || offs[0] != 0 || offs[len(offs)-1] != size-SampleSize {
			t.Errorf("size %d: offsets %v", size, offs)
		}
		for i := 1; i < len(offs); i++ {
			if offs[i] <= offs[i-1] {
				t.Errorf("size %d: offsets not increasing: %v", size, offs)
			}
		}
	}
}

func TestPhase(t *testing.T) {
	var p Progress
	if p.Phase() != PhaseCopy {
		t.Error("new Progress is not in the copy phase")
	}
	p.SetPhase(PhaseVerify)
	if p.Phase() != PhaseVerify {
		t.Error("SetPhase did not stick")
	}
	p.Reset()
	if p.Phase() != PhaseCopy {
		t.Error("Reset left phase " + strconv.Itoa(int(p.Phase())))
	}
}
