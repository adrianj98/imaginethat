package transfer

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/adrianm/imagethat/core/faulttest"
	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

var (
	tmplOnce sync.Once
	tmpl     *faulttest.Template
)

// newVault is an empty vault on disk, opened through store if given (which
// wraps the vault's LocalFS), and its directory.
func newVault(t *testing.T, wrap func(vault.WriteVFS) vault.WriteVFS) (*vault.Session, string) {
	t.Helper()
	tmplOnce.Do(func() { tmpl = faulttest.NewTemplate(t, "transfer-test") })
	dir := filepath.Join(t.TempDir(), "vault")
	tmpl.Dir(t, dir)
	var fs vault.WriteVFS = vault.NewLocalFS(dir)
	if wrap != nil {
		fs = wrap(fs)
	}
	s, err := vault.Open(fs, tmpl.Password)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	return s, dir
}

func pattern(seed byte, n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(i*7) ^ seed
	}
	return b
}

// memSource serves data, optionally changing what a read returns.
type memSource struct {
	data   []byte
	onRead func(p []byte, off int64, n int) error
}

func (m memSource) Size() int64  { return int64(len(m.data)) }
func (m memSource) Close() error { return nil }
func (m memSource) ReadAt(p []byte, off int64) (int, error) {
	if off >= int64(len(m.data)) {
		return 0, io.EOF
	}
	n := copy(p, m.data[off:])
	if m.onRead != nil {
		if err := m.onRead(p, off, n); err != nil {
			return 0, err
		}
	}
	return n, nil
}

func mem(data []byte) xfer.Opener {
	return func() (xfer.Source, error) { return memSource{data: data}, nil }
}

func quick() xfer.Options {
	return xfer.Options{ChunkSize: 8192, BaseDelay: time.Nanosecond, MaxDelay: time.Nanosecond}
}

func temps(t *testing.T, dir string) []string {
	t.Helper()
	var found []string
	_ = filepath.Walk(dir, func(p string, info os.FileInfo, err error) error {
		if err == nil && strings.HasPrefix(info.Name(), ".imagethat-") {
			found = append(found, p)
		}
		return nil
	})
	return found
}

func mustCopy(t *testing.T, s *vault.Session, path string, src xfer.Opener) Result {
	t.Helper()
	res, err := Copy(context.Background(), VaultDest(s), path, src, quick())
	if err != nil {
		t.Fatalf("copy %s: %v", path, err)
	}
	return res
}

func readBack(t *testing.T, s *vault.Session, path string) []byte {
	t.Helper()
	got, err := s.ReadFile(path)
	if err != nil {
		t.Fatalf("read back %s: %v", path, err)
	}
	return got
}

// --- the behaviour vault.CopyIn had ---

func TestCopySurvivesTransientErrors(t *testing.T) {
	s, _ := newVault(t, nil)
	want := pattern(7, 300_000)
	calls := 0
	open := func() (xfer.Source, error) {
		return memSource{data: want, onRead: func([]byte, int64, int) error {
			calls++
			if calls%4 == 0 {
				return errors.New("network blip")
			}
			return nil
		}}, nil
	}
	var p xfer.Progress
	opts := quick()
	opts.Progress = &p
	res, err := Copy(context.Background(), VaultDest(s), "flaky.bin", open, opts)
	if err != nil {
		t.Fatal(err)
	}
	if res.Size != int64(len(want)) || res.Skipped {
		t.Errorf("result %+v", res)
	}
	if !bytes.Equal(readBack(t, s, "flaky.bin"), want) {
		t.Error("bytes differ")
	}
	if _, _, retries := p.Snapshot(); retries == 0 {
		t.Error("retries not counted")
	}
}

func TestCopyFailureLeavesNothing(t *testing.T) {
	s, dir := newVault(t, nil)
	opts := quick()
	opts.Attempts = 2
	open := func() (xfer.Source, error) {
		return memSource{data: pattern(8, 100_000), onRead: func(_ []byte, off int64, _ int) error {
			if off >= 30_000 {
				return errors.New("EIO")
			}
			return nil
		}}, nil
	}
	if _, err := Copy(context.Background(), VaultDest(s), "doomed.bin", open, opts); err == nil {
		t.Fatal("copy should have failed")
	}
	if _, err := s.FileSize("doomed.bin"); err == nil {
		t.Error("a failed copy left a file")
	}
	if left := temps(t, dir); len(left) > 0 {
		t.Errorf("temp files left: %v", left)
	}
}

func TestCopyCancelled(t *testing.T) {
	s, _ := newVault(t, nil)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := Copy(ctx, VaultDest(s), "c.bin", mem(pattern(9, 50_000)), quick()); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want context.Canceled", err)
	}
	if _, err := s.FileSize("c.bin"); err == nil {
		t.Error("a cancelled copy left a file")
	}
}

func TestCopyBetweenVaults(t *testing.T) {
	src, _ := newVault(t, nil)
	dst, _ := newVault(t, nil)
	want := pattern(10, 200_000)
	mustCopy(t, src, "a.bin", mem(want))
	mustCopy(t, dst, "b.bin", src.Opener("a.bin"))
	if !bytes.Equal(readBack(t, dst, "b.bin"), want) {
		t.Error("bytes differ")
	}
}

func TestCopyStartsOverAfterWriteFailure(t *testing.T) {
	var ffs *faulttest.FS
	s, dir := newVault(t, func(v vault.WriteVFS) vault.WriteVFS { ffs = faulttest.NewFS(v); return ffs })
	ffs.FailWrites(2, 100_000, errors.New("share went away"))
	want := pattern(11, 300_000)
	mustCopy(t, s, "again.bin", mem(want))
	if !bytes.Equal(readBack(t, s, "again.bin"), want) {
		t.Error("bytes differ")
	}
	if left := temps(t, dir); len(left) > 0 {
		t.Errorf("temp files left: %v", left)
	}
}

func TestCopyDoesNotRetryFullDisk(t *testing.T) {
	var ffs *faulttest.FS
	s, _ := newVault(t, func(v vault.WriteVFS) vault.WriteVFS { ffs = faulttest.NewFS(v); return ffs })
	ffs.FailWrites(1, 10_000, syscall.ENOSPC)
	if _, err := Copy(context.Background(), VaultDest(s), "full.bin", mem(pattern(12, 50_000)), quick()); !errors.Is(err, syscall.ENOSPC) {
		t.Fatalf("err = %v, want ENOSPC", err)
	}
}

func TestCopyGivesUpOnEndlessWriteFailures(t *testing.T) {
	var ffs *faulttest.FS
	s, _ := newVault(t, func(v vault.WriteVFS) vault.WriteVFS { ffs = faulttest.NewFS(v); return ffs })
	ffs.FailWrites(1000, 10_000, syscall.EIO)
	opts := quick()
	opts.Attempts = 3
	if _, err := Copy(context.Background(), VaultDest(s), "never.bin", mem(pattern(13, 50_000)), opts); !errors.Is(err, syscall.EIO) {
		t.Fatalf("err = %v, want EIO after giving up", err)
	}
}

func TestLandedCommitOwnCounts(t *testing.T) {
	var ffs *faulttest.FS
	s, _ := newVault(t, func(v vault.WriteVFS) vault.WriteVFS { ffs = faulttest.NewFS(v); return ffs })
	ffs.FailRename(1, true, syscall.ETIMEDOUT)
	want := pattern(14, 100_000)
	mustCopy(t, s, "landed.bin", mem(want))
	if !bytes.Equal(readBack(t, s, "landed.bin"), want) {
		t.Error("bytes differ")
	}
	if list, err := s.ListDir(""); err != nil || len(list) != 1 {
		t.Errorf("listing %v, %v; want exactly one file", list, err)
	}
}

// --- new behaviour ---

func TestCopySkipsIdentical(t *testing.T) {
	s, _ := newVault(t, nil)
	data := pattern(15, 700_000)
	mustCopy(t, s, "same.bin", mem(data))
	if res := mustCopy(t, s, "same.bin", mem(data)); !res.Skipped || res.Size != int64(len(data)) {
		t.Errorf("second copy: %+v, want skipped", res)
	}
}

func TestCopyConflictSameSize(t *testing.T) {
	s, _ := newVault(t, nil)
	mustCopy(t, s, "x.bin", mem(pattern(16, 700_000)))
	other := pattern(17, 700_000)
	if _, err := Copy(context.Background(), VaultDest(s), "x.bin", mem(other), quick()); !errors.Is(err, ErrConflict) {
		t.Fatalf("err = %v, want ErrConflict", err)
	}
	if bytes.Equal(readBack(t, s, "x.bin"), other) {
		t.Error("the existing file was replaced")
	}
}

func TestCopyConflictOtherSize(t *testing.T) {
	s, _ := newVault(t, nil)
	mustCopy(t, s, "y.bin", mem(pattern(18, 1000)))
	if _, err := Copy(context.Background(), VaultDest(s), "y.bin", mem(pattern(18, 1001)), quick()); !errors.Is(err, ErrConflict) {
		t.Fatalf("err = %v, want ErrConflict", err)
	}
}

func TestVerifyCatchesSourceMisreadAndResends(t *testing.T) {
	s, _ := newVault(t, nil)
	want := pattern(19, 300_000)
	flipped := false
	open := func() (xfer.Source, error) {
		return memSource{data: want, onRead: func(p []byte, off int64, n int) error {
			if !flipped && off <= 150_000 && 150_000 < off+int64(n) {
				p[150_000-off] ^= 0xff
				flipped = true
			}
			return nil
		}}, nil
	}
	var p xfer.Progress
	opts := quick()
	opts.Progress = &p
	if _, err := Copy(context.Background(), VaultDest(s), "misread.bin", open, opts); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(readBack(t, s, "misread.bin"), want) {
		t.Error("the copy kept the misread byte")
	}
	if _, _, retries := p.Snapshot(); retries != 1 {
		t.Errorf("retries = %d, want 1 (the resend)", retries)
	}
}

func TestVerifyFailsTwiceLeavesNothing(t *testing.T) {
	s, dir := newVault(t, nil)
	want := pattern(20, 300_000)
	copies := 0
	open := func() (xfer.Source, error) {
		return memSource{data: want, onRead: func(p []byte, off int64, n int) error {
			// The copying reads always see a wrong byte; the verifying
			// reads (every other open, after the first) see the truth.
			if copies%2 == 0 && off <= 150_000 && 150_000 < off+int64(n) {
				p[150_000-off] ^= 0xff
			}
			return nil
		}}, nil
	}
	counting := func() (xfer.Source, error) {
		src, err := open()
		copies++
		return src, err
	}
	_, err := Copy(context.Background(), VaultDest(s), "bad.bin", counting, quick())
	if !errors.Is(err, ErrMismatch) {
		t.Fatalf("err = %v, want ErrMismatch", err)
	}
	if _, err := s.FileSize("bad.bin"); err == nil {
		t.Error("a mismatched copy was left in place")
	}
	if left := temps(t, dir); len(left) > 0 {
		t.Errorf("temp files left: %v", left)
	}
}

func TestSourceEditedAfterCopy(t *testing.T) {
	s, _ := newVault(t, nil)
	first, edited := pattern(21, 300_000), pattern(22, 300_123)
	opens := 0
	open := func() (xfer.Source, error) {
		opens++
		if opens == 1 {
			return memSource{data: first}, nil
		}
		return memSource{data: edited}, nil
	}
	if _, err := Copy(context.Background(), VaultDest(s), "edited.bin", open, quick()); !errors.Is(err, xfer.ErrSourceChanged) {
		t.Fatalf("err = %v, want ErrSourceChanged", err)
	}
	if _, err := s.FileSize("edited.bin"); err == nil {
		t.Error("a copy of a changed source was left in place")
	}
}

// After a failed commit, a retry that finds a same-size file put there by
// someone else must not take it for its own.
func TestLandedCommitMustMatchContent(t *testing.T) {
	plant := &plantFS{}
	s, dir := newVault(t, func(v vault.WriteVFS) vault.WriteVFS { plant.WriteVFS = v; return plant })
	other, err := vault.OpenLocal(dir, tmpl.Password)
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	someoneElses := bytes.Repeat([]byte{7}, 200_000)
	plant.plant = func() {
		if _, err := other.Create("p.bin", bytes.NewReader(someoneElses)); err != nil {
			t.Errorf("plant: %v", err)
		}
	}
	_, err = Copy(context.Background(), VaultDest(s), "p.bin", mem(pattern(23, 200_000)), quick())
	if !errors.Is(err, ErrConflict) {
		t.Fatalf("err = %v, want ErrConflict", err)
	}
	if got, _ := other.ReadFile("p.bin"); !bytes.Equal(got, someoneElses) {
		t.Error("the other device's file was changed")
	}
}

type plantFS struct {
	vault.WriteVFS
	plant   func()
	planted bool
}

func (f *plantFS) Rename(oldPath, newPath string) error {
	if !f.planted && strings.Contains(oldPath, ".imagethat-upload-") {
		f.planted = true
		f.plant()
		return syscall.EIO
	}
	return f.WriteVFS.Rename(oldPath, newPath)
}

func TestEmptyFile(t *testing.T) {
	s, _ := newVault(t, nil)
	mustCopy(t, s, "empty", mem(nil))
	if got := readBack(t, s, "empty"); len(got) != 0 {
		t.Errorf("read back %d bytes", len(got))
	}
	if res := mustCopy(t, s, "empty", mem(nil)); !res.Skipped {
		t.Error("an identical empty file was not skipped")
	}
}

func TestCancelDuringVerifyKeepsFile(t *testing.T) {
	s, _ := newVault(t, nil)
	want := pattern(24, 300_000)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	opens := 0
	open := func() (xfer.Source, error) {
		opens++
		if opens == 2 { // the verifying re-read
			cancel()
		}
		return memSource{data: want}, nil
	}
	if _, err := Copy(ctx, VaultDest(s), "kept.bin", open, quick()); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want context.Canceled", err)
	}
	if !bytes.Equal(readBack(t, s, "kept.bin"), want) {
		t.Error("the committed file was not kept whole")
	}
}

func TestPhaseDuringVerify(t *testing.T) {
	s, _ := newVault(t, nil)
	var p xfer.Progress
	opts := quick()
	opts.Progress = &p
	var seen []xfer.Phase
	opens := 0
	open := func() (xfer.Source, error) {
		opens++
		seen = append(seen, p.Phase())
		return memSource{data: pattern(25, 100_000)}, nil
	}
	if _, err := Copy(context.Background(), VaultDest(s), "phase.bin", open, opts); err != nil {
		t.Fatal(err)
	}
	if len(seen) < 2 || seen[0] != xfer.PhaseCopy || seen[len(seen)-1] != xfer.PhaseVerify {
		t.Errorf("phases at each open: %v, want copy first and verify last", seen)
	}
	if p.Phase() != xfer.PhaseCopy {
		t.Error("phase not back to copy after the copy")
	}
}

// A copy's context must reach the storage, or cancelling cannot stop a
// write that is blocked on the network.
func TestCancelReachesABlockedWrite(t *testing.T) {
	store := &ctxTemps{}
	s, dir := newVault(t, func(v vault.WriteVFS) vault.WriteVFS { store.WriteVFS = v; return store })
	ctx, cancel := context.WithCancel(context.Background())
	time.AfterFunc(50*time.Millisecond, cancel)
	done := make(chan error, 1)
	go func() {
		_, err := Copy(ctx, VaultDest(s), "blocked.bin", mem(pattern(3, 100_000)), quick())
		done <- err
	}()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Errorf("err = %v, want context.Canceled", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Copy did not return within 2s of being cancelled")
	}
	if store.got == nil {
		t.Error("the storage was never given the copy's context")
	}
	if left := temps(t, dir); len(left) > 0 {
		t.Errorf("temp files left: %v", left)
	}
}

type ctxTemps struct {
	vault.WriteVFS
	got context.Context
}

func (c *ctxTemps) CreateTempContext(ctx context.Context, dir, pattern string) (io.WriteCloser, string, error) {
	c.got = ctx
	out, p, err := c.WriteVFS.CreateTemp(dir, pattern)
	if err != nil {
		return nil, "", err
	}
	return blockedWriter{out, ctx}, p, nil
}

type blockedWriter struct {
	io.WriteCloser
	ctx context.Context
}

func (b blockedWriter) Write([]byte) (int, error) {
	<-b.ctx.Done()
	return 0, b.ctx.Err()
}

func TestCopyMissingSource(t *testing.T) {
	src, _ := newVault(t, nil)
	dst, dir := newVault(t, nil)
	if _, err := Copy(context.Background(), VaultDest(dst), "x.bin", src.Opener("nope.bin"), quick()); !errors.Is(err, vault.ErrNotFound) {
		t.Fatalf("err = %v, want ErrNotFound", err)
	}
	if left := temps(t, dir); len(left) > 0 {
		t.Errorf("temp files left: %v", left)
	}
}

// Damage to the copy shows up as a decrypt failure, not a different hash. It
// must still be removed and copied again, not left in place, where a re-run
// would skip it by samples.
func TestDamagedCopyIsResent(t *testing.T) {
	damage := &damageOnce{}
	s, _ := newVault(t, func(v vault.WriteVFS) vault.WriteVFS { damage.WriteVFS = v; return damage })
	want := pattern(42, 300_000)
	var p xfer.Progress
	opts := quick()
	opts.Progress = &p
	if _, err := Copy(context.Background(), VaultDest(s), "dmg.bin", mem(want), opts); err != nil {
		t.Fatalf("copy: %v", err)
	}
	if !damage.done {
		t.Fatal("the read-back was never damaged")
	}
	if !bytes.Equal(readBack(t, s, "dmg.bin"), want) {
		t.Error("bytes differ")
	}
	if _, _, retries := p.Snapshot(); retries != 1 {
		t.Errorf("retries = %d, want 1 (the resend)", retries)
	}
}

// damageOnce makes the first committed (not temp) file read back damaged,
// as storage holding a bad block would, until that file is removed.
type damageOnce struct {
	vault.WriteVFS
	done    bool // a damaged read was served
	removed bool // the damaged file is gone; later copies read clean
}

func (d *damageOnce) ReadAt(path string, off int64, buf []byte) (int, error) {
	n, err := d.WriteVFS.ReadAt(path, off, buf)
	if !d.removed && n > 1000 && !strings.Contains(path, ".imagethat-") &&
		!strings.HasSuffix(path, "gocryptfs.diriv") && !strings.HasSuffix(path, "gocryptfs.conf") {
		buf[n/2] ^= 0xff
		d.done = true
	}
	return n, err
}

func (d *damageOnce) Remove(path string) error {
	if d.done {
		d.removed = true
	}
	return d.WriteVFS.Remove(path)
}

func (d *damageOnce) RemoveAll(path string) error {
	if d.done {
		d.removed = true
	}
	return d.WriteVFS.RemoveAll(path)
}
