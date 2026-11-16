package vault

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/adrianm/imagethat/core/xfer"
)

// blipSource serves data and fails every failEvery-th ReadAt.
// quick makes retries instant: a real sleep would only slow the tests.
func quick() xfer.Options {
	return xfer.Options{ChunkSize: 8192, BaseDelay: time.Nanosecond, MaxDelay: time.Nanosecond}
}

// failAfter fails every read at or beyond limit.
// countingVFS counts the ciphertext bytes read through it.
type countingVFS struct {
	VFS
	read *int64
}

func (c countingVFS) ReadAt(p string, off int64, buf []byte) (int, error) {
	n, err := c.VFS.ReadAt(p, off, buf)
	*c.read += int64(n)
	return n, err
}

func TestCacheFileReadsThroughWithoutCacher(t *testing.T) {
	src, dir := openWritable(t)
	if _, err := src.Create("big.bin", bytes.NewReader(patternBytes(11, 100_000))); err != nil {
		t.Fatal(err)
	}
	read := new(int64)
	s, err := Open(countingVFS{NewLocalFS(dir), read}, fixturePassword)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.CacheFile(context.Background(), "big.bin", quick()); err != nil {
		t.Fatal(err)
	}
	cipherPath, _ := s.CipherPath("big.bin")
	size, _ := NewLocalFS(dir).FileSize(cipherPath)
	if *read != size {
		t.Fatalf("read %d ciphertext bytes, want the whole file (%d)", *read, size)
	}
	if s.IsCached("big.bin") {
		t.Fatal("IsCached is true without a Cacher backend")
	}
}

// writeFaults makes the storage under a session fail on demand.
func leftoverTemps(t *testing.T, dir string) []string {
	t.Helper()
	found, err := filepath.Glob(filepath.Join(dir, uploadTempPrefix+"*"))
	if err != nil {
		t.Fatal(err)
	}
	return found
}

func TestCreateClearsStaleTempsOnly(t *testing.T) {
	s, dir := openWritable(t)
	stale := filepath.Join(dir, uploadTempPrefix+"stale")
	fresh := filepath.Join(dir, uploadTempPrefix+"fresh")
	for _, p := range []string{stale, fresh} {
		if err := os.WriteFile(p, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	old := time.Now().Add(-2 * staleTempAge)
	if err := os.Chtimes(stale, old, old); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Create("sweep.bin", bytes.NewReader([]byte("hello"))); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(stale); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("stale temp survived: %v", err)
	}
	if _, err := os.Stat(fresh); err != nil {
		t.Errorf("a temp that may still be in use was removed: %v", err)
	}
}

// ctxTemps is storage whose temp files can be told to stop.
// blockedWriter is an upload on a link that stands still: a write returns
// only when the copy is cancelled.
// A copy's context must reach the storage, or cancelling cannot stop a write
// that is blocked on the network.