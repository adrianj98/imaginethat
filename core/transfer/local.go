package transfer

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/adrianm/imagethat/core/xfer"
)

// tempPrefix marks a file still being written, the same mark vaults use.
const tempPrefix = ".imagethat-upload-"

// staleTempAge is how long a temp file may sit untouched before a later copy
// takes it for a crash's leftover and removes it.
const staleTempAge = 24 * time.Hour

// tempFile is what Put writes into. Tests wrap it to make writes fail.
type tempFile interface {
	io.Writer
	Sync() error
	Close() error
	Name() string
}

type localDest struct {
	root string
	// wrap, if set, wraps each temp file (tests).
	wrap func(tempFile) tempFile
}

// swept holds the folders already swept for stale temps in this run. It is
// shared by every destination, since each copy makes its own.
var swept sync.Map

// LocalDest writes plain files under root, a folder on this device (which
// may be a network share). Paths are relative to root and may not leave it.
func LocalDest(root string) Dest { return &localDest{root: root} }

// abs resolves a destination path, refusing one that is empty, absolute or
// climbs out of root.
func (d *localDest) abs(p string) (string, error) {
	clean := path.Clean("/" + p)
	if p == "" || strings.HasPrefix(p, "/") || clean == "/" || strings.Contains("/"+p+"/", "/../") {
		return "", &fs.PathError{Op: "copy", Path: p, Err: fs.ErrInvalid}
	}
	return filepath.Join(d.root, filepath.FromSlash(clean)), nil
}

func (d *localDest) Put(ctx context.Context, p string, r io.Reader) (int64, error) {
	final, err := d.abs(p)
	if err != nil {
		return 0, err
	}
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	dir := filepath.Dir(final)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return 0, err
	}
	d.sweep(dir)
	if _, err := os.Lstat(final); err == nil {
		return 0, &fs.PathError{Op: "copy", Path: p, Err: fs.ErrExist}
	}

	f, err := os.CreateTemp(dir, tempPrefix+"*")
	if err != nil {
		return 0, err
	}
	var tmp tempFile = f
	if d.wrap != nil {
		tmp = d.wrap(tmp)
	}
	committed := false
	defer func() {
		if !committed {
			tmp.Close()
			os.Remove(f.Name())
		}
	}()

	n, err := io.Copy(tmp, ctxReader{ctx, r})
	if err != nil {
		return n, err
	}
	// A temp file is private (0600); the finished file is for people, so
	// others on the Mac or the share may read it, as with Finder's copies.
	if err := f.Chmod(0o644); err != nil {
		return n, err
	}
	if err := tmp.Sync(); err != nil {
		return n, err
	}
	if err := tmp.Close(); err != nil {
		return n, err
	}
	if err := publish(f.Name(), final); err != nil {
		return n, err
	}
	committed = true
	return n, nil
}

// publish gives the finished temp file its final name without ever
// replacing a file that is already there. A hard link fails when the name is
// taken, which a rename would not. Filesystems without hard links (some
// network shares) get a check and a rename instead, which can lose a race
// against another writer of the same name.
func publish(tmp, final string) error {
	err := os.Link(tmp, final)
	if err == nil {
		return os.Remove(tmp)
	}
	if errors.Is(err, fs.ErrExist) {
		os.Remove(tmp)
		return err
	}
	if !errors.Is(err, syscall.ENOTSUP) && !errors.Is(err, syscall.EPERM) &&
		!errors.Is(err, syscall.EOPNOTSUPP) && !errors.Is(err, syscall.EXDEV) {
		return err
	}
	if _, err := os.Lstat(final); err == nil {
		os.Remove(tmp)
		return &fs.PathError{Op: "copy", Path: final, Err: fs.ErrExist}
	}
	return os.Rename(tmp, final)
}

// sweep removes temp files a crash left in dir, once per directory. A copy
// in progress elsewhere keeps writing to its temp file, so only ones
// untouched for a day go.
func (d *localDest) sweep(dir string) {
	if _, seen := swept.LoadOrStore("local:"+dir, true); seen {
		return
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, e := range entries {
		if !strings.HasPrefix(e.Name(), tempPrefix) || e.IsDir() {
			continue
		}
		if info, err := e.Info(); err == nil && time.Since(info.ModTime()) > staleTempAge {
			os.Remove(filepath.Join(dir, e.Name()))
		}
	}
}

func (d *localDest) Open(p string) xfer.Opener {
	final, err := d.abs(p)
	if err != nil {
		return func() (xfer.Source, error) { return nil, err }
	}
	return xfer.OpenFile(final)
}

func (d *localDest) Size(_ context.Context, p string) (int64, error) {
	final, err := d.abs(p)
	if err != nil {
		return 0, err
	}
	info, err := os.Stat(final)
	if err != nil {
		return 0, err
	}
	if !info.Mode().IsRegular() {
		return 0, fmt.Errorf("%s: %w", p, ErrConflict)
	}
	return info.Size(), nil
}

func (d *localDest) Remove(_ context.Context, p string) error {
	final, err := d.abs(p)
	if err != nil {
		return err
	}
	return os.Remove(final)
}

// ctxReader stops a copy between reads once ctx is cancelled.
type ctxReader struct {
	ctx context.Context
	r   io.Reader
}

func (c ctxReader) Read(p []byte) (int, error) {
	if err := c.ctx.Err(); err != nil {
		return 0, err
	}
	return c.r.Read(p)
}
