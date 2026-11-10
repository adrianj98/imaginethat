//go:build shimtest

package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/adrianm/imagethat/core/cache"
)

// The fixture is the one core/vault's tests use: made by the real gocryptfs
// binary (see core/vault/fixture_test.go).
const (
	fixtureDir      = "../core/vault/testdata/vault"
	fixturePassword = "test-password-123"
)

// copyFixture makes a writable copy of the fixture vault in a folder of its
// own, so a folder source over its parent lists it as a vault.
func copyFixture(t *testing.T) string {
	t.Helper()
	if _, err := os.Stat(filepath.Join(fixtureDir, "gocryptfs.conf")); err != nil {
		t.Skipf("fixture vault missing: %v", err)
	}
	dir := filepath.Join(t.TempDir(), "vault")
	if err := os.CopyFS(dir, os.DirFS(fixtureDir)); err != nil {
		t.Fatal(err)
	}
	// gocryptfs writes bookkeeping files read-only; the copy must be writable
	// for rename-over and remove to work.
	_ = filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			_ = os.Chmod(p, 0o600)
		}
		return nil
	})
	return dir
}

func pattern(seed byte, n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(i*7+int(seed)) ^ byte(i>>8)
	}
	return b
}

// Settings sizes and clears the folder the source manager keeps vault
// previews in.
func TestThumbCacheExports(t *testing.T) {
	tResetSource()
	t.Cleanup(tResetSource)
	managerDir := t.TempDir()
	if rc := tSourceInit(managerDir); rc != 0 {
		t.Fatalf("SourceManagerInit = %d", rc)
	}
	vaultDir := copyFixture(t)
	id := addFolder(t, filepath.Dir(vaultDir))
	var vid string
	jok(t, tSourceUnlock(id, filepath.Base(vaultDir), fixturePassword, false), &vid)
	if jpeg, msg := tSourceThumbnail(vid, "photo.jpg", 64); msg != "" || len(jpeg) == 0 {
		t.Fatalf("SourceThumbnail = %d bytes, %q", len(jpeg), msg)
	}

	thumbs := filepath.Join(managerDir, "thumbnails")
	if tThumbCacheSize(thumbs) <= 0 {
		t.Fatal("ThumbCacheSize reports nothing stored")
	}
	if rc := tThumbCacheClear(thumbs); rc != rcOK {
		t.Errorf("ThumbCacheClear = %d", rc)
	}
	if n := tThumbCacheSize(thumbs); n != 0 {
		t.Errorf("ThumbCacheSize after clear = %d", n)
	}
	if rc := tThumbCacheClear(""); rc == rcOK {
		t.Error("ThumbCacheClear with no folder should be refused")
	}
}

func TestNetworkCacheExports(t *testing.T) {
	dir := t.TempDir()
	r, err := cache.SharedRanges(dir, 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := r.Write("a", "v1", 4096, 0, pattern(1, 4096)); err != nil {
		t.Fatal(err)
	}
	if n := tNetworkCacheSize(dir); n < 4096 {
		t.Fatalf("NetworkCacheSize = %d, want at least 4096", n)
	}
	// A limit below what is held evicts down to it.
	if rc := tNetworkCacheLimit(dir, 1); rc != rcOK {
		t.Errorf("NetworkCacheLimit = %d", rc)
	}
	if n := tNetworkCacheSize(dir); n >= 4096 {
		t.Errorf("NetworkCacheSize after a 1-byte limit = %d", n)
	}
	if rc := tNetworkCacheLimit(dir, 1<<30); rc != rcOK {
		t.Errorf("NetworkCacheLimit = %d", rc)
	}
	if err := r.Write("b", "v1", 4096, 0, pattern(2, 4096)); err != nil {
		t.Fatal(err)
	}
	if rc := tNetworkCacheClear(dir); rc != rcOK {
		t.Errorf("NetworkCacheClear = %d", rc)
	}
	if n := tNetworkCacheSize(dir); n != 0 {
		t.Errorf("NetworkCacheSize after clear = %d", n)
	}
}
