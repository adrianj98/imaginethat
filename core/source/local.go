package source

import (
	"context"
	"fmt"
	"os"
	"path/filepath"

	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// LocalID is the reserved ID of the files on this machine, rooted at "/". It
// is never saved or listed, and is accepted only as a copy's FromSource, so a
// file from Finder can be copied in without adding a source for it. Paths are
// absolute without the leading slash.
const LocalID = "local"

var errLocalCopyOnly = fmt.Errorf("source: %s can only be copied from: %w", LocalID, vault.ErrPermission)

// localSource reads files by absolute path. It cannot be listed or written.
type localSource struct{}

func (localSource) List(context.Context, string) ([]Entry, error) { return nil, errLocalCopyOnly }

func (localSource) Open(_ context.Context, p string) (xfer.Source, error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return nil, err
	}
	f, err := os.Open(filepath.Join("/", filepath.FromSlash(clean)))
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
	return &localFile{File: f, size: fi.Size()}, nil
}

func (localSource) Close() error { return nil }

type localFile struct {
	*os.File
	size int64
}

func (f *localFile) Size() int64 { return f.size }

// copySource is the source a copy reads from: LocalID or anything Open takes.
func (m *Manager) copySource(ctx context.Context, id string) (Source, error) {
	if id == LocalID {
		return localSource{}, nil
	}
	return m.Open(ctx, id)
}
