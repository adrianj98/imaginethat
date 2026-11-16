//go:build shimtest

package main

import (
	"bytes"
	"context"
	"fmt"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/adrianm/imagethat/core/remote"
	"github.com/adrianm/imagethat/core/transfer"
	"github.com/adrianm/imagethat/core/xfer"
)

func spec(t *testing.T, m map[string]any) string {
	t.Helper()
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestCopyEveryLocalKind(t *testing.T) {
	a, _ := openCopy(t)
	b, _ := openCopy(t)
	want := pattern(7, 300_000)
	src := filepath.Join(t.TempDir(), "photo.jpg")
	if err := os.WriteFile(src, want, 0o600); err != nil {
		t.Fatal(err)
	}
	out := t.TempDir()
	j := tJobNew()
	defer tJobFree(j)

	copies := []struct {
		name     string
		src, dst map[string]any
	}{
		{"file to vault", map[string]any{"kind": "file", "path": src}, map[string]any{"kind": "vault", "session": a, "path": "in/photo.jpg"}},
		{"vault to vault", map[string]any{"kind": "vault", "session": a, "path": "in/photo.jpg"}, map[string]any{"kind": "vault", "session": b, "path": "copied-in.jpg"}},
		{"vault to folder", map[string]any{"kind": "vault", "session": b, "path": "copied-in.jpg"}, map[string]any{"kind": "dir", "root": out, "path": "export/photo.jpg"}},
		{"file to folder", map[string]any{"kind": "file", "path": src}, map[string]any{"kind": "dir", "root": out, "path": "plain.jpg"}},
	}
	if err := tMkdir(a, "in"); err != 0 {
		t.Fatalf("mkdir: %d", err)
	}
	for _, c := range copies {
		if rc := tCopy(j, spec(t, c.src), spec(t, c.dst)); rc != 0 {
			t.Fatalf("%s: rc %d", c.name, rc)
		}
	}
	if got, err := tDecryptFile(b, "copied-in.jpg"); err != nil || !bytes.Equal(got, want) {
		t.Errorf("vault b: %v, equal %v", err, bytes.Equal(got, want))
	}
	for _, p := range []string{"export/photo.jpg", "plain.jpg"} {
		if got, err := os.ReadFile(filepath.Join(out, p)); err != nil || !bytes.Equal(got, want) {
			t.Errorf("%s: %v, equal %v", p, err, bytes.Equal(got, want))
		}
	}

	// The same copy again is skipped; a different file there is a conflict.
	again := spec(t, copies[3].dst)
	if rc := tCopy(j, spec(t, copies[3].src), again); rc != 1 {
		t.Errorf("identical copy again: rc %d, want 1 (skipped)", rc)
	}
	other := filepath.Join(t.TempDir(), "other.jpg")
	if err := os.WriteFile(other, pattern(8, 300_000), 0o600); err != nil {
		t.Fatal(err)
	}
	if rc := tCopy(j, spec(t, map[string]any{"kind": "file", "path": other}), again); rc != rcConflict {
		t.Errorf("different file onto an existing one: rc %d, want %d", rc, rcConflict)
	}
}

func TestCopyBadSpecs(t *testing.T) {
	a, _ := openCopy(t)
	j := tJobNew()
	defer tJobFree(j)
	file := spec(t, map[string]any{"kind": "file", "path": "/nonexistent"})
	for name, c := range map[string][2]string{
		"not json":          {"{", file},
		"unknown kind":      {spec(t, map[string]any{"kind": "tape"}), file},
		"file as dest":      {file, file},
		"dir as source":     {spec(t, map[string]any{"kind": "dir", "root": "/", "path": "x"}), file},
		"no such session":   {file, spec(t, map[string]any{"kind": "vault", "session": 9999, "path": "x"})},
		"server not opened": {file, spec(t, map[string]any{"kind": "server", "handle": 9999, "vaultID": "v", "path": "x"})},
	} {
		if rc := tCopy(j, c[0], c[1]); rc >= 0 {
			t.Errorf("%s: rc %d, want an error", name, rc)
		}
	}
	_ = a
	if rc := tJobPhase(9999); rc != -1 {
		t.Errorf("phase of an unknown job = %d, want -1", rc)
	}
	if rc := tJobPhase(j); rc != 0 {
		t.Errorf("phase of an idle job = %d, want 0", rc)
	}
}

func TestCopyCodes(t *testing.T) {
	for _, c := range []struct {
		err  error
		want int
	}{
		{fmt.Errorf("verify: %w", xfer.ErrSourceChanged), rcSourceChanged},
		{fmt.Errorf("x: %w", transfer.ErrMismatch), rcMismatch},
		{fmt.Errorf("x: %w", transfer.ErrConflict), rcConflict},
		{context.Canceled, rcCancelled},
		{remote.ErrLocked, rcLocked},
	} {
		if got := tCopyRC(c.err); got != c.want {
			t.Errorf("copyRC(%v) = %d, want %d", c.err, got, c.want)
		}
	}
}
