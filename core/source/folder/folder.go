// Package folder is the source type for a plain folder on this machine, or on
// a mounted network share.
package folder

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/adrianm/imagethat/core/cache"
	"github.com/adrianm/imagethat/core/localfs"
	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// Type is the folder source type.
type Type struct {
	// Ranges is the shared network cache. When set, a vault on a network
	// mount is read through it; the app sets it at start-up.
	Ranges *cache.Ranges
}

// Default is the registered folder type.
var Default = &Type{}

func init() { source.Register(Default) }

func (*Type) Info() source.TypeInfo {
	return source.TypeInfo{ID: "folder", Name: "Folder", Icon: "folder", Section: source.SectionFolders, Order: 0}
}

func (*Type) Fields() []source.Field {
	return []source.Field{{ID: "path", Label: "Folder", Kind: source.FieldFolder, Required: true}}
}

// DisplayName is the folder's own name.
func (*Type) DisplayName(cfg source.Config) string {
	return filepath.Base(absPath(cfg.Values["path"]))
}

// Available reports whether the folder exists now.
func (*Type) Available(cfg source.Config) bool {
	fi, err := os.Stat(cfg.Values["path"])
	return err == nil && fi.IsDir()
}

// Normalize turns the path into its absolute form.
func (*Type) Normalize(values map[string]string) map[string]string {
	out := make(map[string]string, len(values))
	for k, v := range values {
		out[k] = v
	}
	out["path"] = absPath(values["path"])
	return out
}

func absPath(p string) string {
	if abs, err := filepath.Abs(p); err == nil {
		return abs
	}
	return filepath.Clean(p)
}

func (t *Type) Connect(_ context.Context, cfg source.Config, _ source.Host) (source.Source, error) {
	root, err := filepath.Abs(cfg.Values["path"])
	if err != nil {
		return nil, err
	}
	fi, err := os.Stat(root)
	if err != nil {
		return nil, err
	}
	if !fi.IsDir() {
		return nil, fmt.Errorf("%w: %s is not a folder", vault.ErrInvalidPath, root)
	}
	return &Source{root: root, ranges: t.Ranges}, nil
}

// Source is one connected folder.
type Source struct {
	root   string
	ranges *cache.Ranges
}

var (
	_ source.Namer        = (*Type)(nil)
	_ source.Availability = (*Type)(nil)
	_ source.Normalizer   = (*Type)(nil)
	_ source.Writer       = (*Source)(nil)
	_ source.VaultStorage = (*Source)(nil)
	_ source.Aborter      = (*writer)(nil)
)

// abs turns a source path into a path on disk, rejecting any that could leave
// the folder.
func (s *Source) abs(p string) (string, error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return "", err
	}
	return filepath.Join(s.root, filepath.FromSlash(clean)), nil
}

func (s *Source) List(_ context.Context, p string) ([]source.Entry, error) {
	dir, err := s.abs(p)
	if err != nil {
		return nil, err
	}
	des, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	out := make([]source.Entry, 0, len(des))
	for _, de := range des {
		name := de.Name()
		if strings.HasPrefix(name, ".") {
			continue
		}
		full := filepath.Join(dir, name)
		fi, err := os.Stat(full) // follows symlinks
		if err != nil {
			continue // a dangling link or a file that just went away
		}
		e := source.Entry{Name: name, Size: fi.Size(), ModTime: fi.ModTime()}
		if fi.IsDir() {
			e.Kind, e.Size = source.KindDir, 0
			_, err := os.Stat(filepath.Join(full, "gocryptfs.conf"))
			e.VaultRoot = err == nil
		} else {
			e.Kind, e.ContentType = source.Classify(name)
		}
		out = append(out, e)
	}
	return out, nil
}

func (s *Source) Open(_ context.Context, p string) (xfer.Source, error) {
	full, err := s.abs(p)
	if err != nil {
		return nil, err
	}
	f, err := os.Open(full)
	if err != nil {
		return nil, err
	}
	fi, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, err
	}
	if fi.IsDir() {
		f.Close()
		return nil, fmt.Errorf("%w: %q is a folder", vault.ErrInvalidPath, p)
	}
	return &file{File: f, size: fi.Size()}, nil
}

func (*Source) Close() error { return nil }

type file struct {
	*os.File
	size int64
}

func (f *file) Size() int64 { return f.size }

// Create makes the file's missing parent folders. The bytes go to a hidden
// temp file beside it, which is renamed into place on Close, so a partly
// written file is never listed.
func (s *Source) Create(_ context.Context, p string) (io.WriteCloser, error) {
	full, err := s.abs(p)
	if err != nil {
		return nil, err
	}
	if full == s.root {
		return nil, fmt.Errorf("%w: no file name", vault.ErrInvalidPath)
	}
	dir := filepath.Dir(full)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	tmp, err := os.CreateTemp(dir, ".tmp-")
	if err != nil {
		return nil, err
	}
	return &writer{File: tmp, dest: full}, nil
}

type writer struct {
	*os.File
	dest string
	once sync.Once
	err  error // the result of whichever of Close or Abort ran first
}

func (w *writer) Close() error {
	w.once.Do(func() { w.err = w.commit() })
	return w.err
}

func (w *writer) commit() error {
	if err := w.File.Close(); err != nil {
		os.Remove(w.Name())
		return err
	}
	if err := os.Chmod(w.Name(), 0o644); err != nil {
		os.Remove(w.Name())
		return err
	}
	if err := os.Rename(w.Name(), w.dest); err != nil {
		os.Remove(w.Name())
		return err
	}
	return nil
}

// Abort discards the temp file; nothing appears under the final name.
func (w *writer) Abort() error {
	w.once.Do(func() {
		w.File.Close()
		w.err = os.Remove(w.Name())
	})
	return w.err
}

func (s *Source) Mkdir(_ context.Context, p string) error {
	full, err := s.abs(p)
	if err != nil {
		return err
	}
	return os.Mkdir(full, 0o755)
}

func (s *Source) Delete(_ context.Context, p string) error {
	full, err := s.abs(p)
	if err != nil {
		return err
	}
	if full == s.root {
		return fmt.Errorf("%w: cannot delete the root", vault.ErrInvalidPath)
	}
	if _, err := os.Lstat(full); err != nil {
		return err
	}
	return os.RemoveAll(full)
}

func (s *Source) Rename(_ context.Context, from, to string) error {
	src, err := s.abs(from)
	if err != nil {
		return err
	}
	dst, err := s.abs(to)
	if err != nil {
		return err
	}
	if _, err := os.Lstat(dst); err == nil {
		return fmt.Errorf("%w: %q", fs.ErrExist, to)
	} else if !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return os.Rename(src, dst)
}

// VaultFS is the storage for the vault in folder root.
func (s *Source) VaultFS(root string) (vault.VFS, error) {
	dir, err := s.abs(root)
	if err != nil {
		return nil, err
	}
	return localfs.VFS(dir, s.ranges)
}

// VaultKey is the vault folder's absolute path, which is where the saved
// password for it is already stored.
func (s *Source) VaultKey(root string) string {
	dir, err := s.abs(root)
	if err != nil {
		return ""
	}
	return dir
}
