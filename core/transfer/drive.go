package transfer

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	"io/fs"
	"mime"
	"path"
	"strings"
	"sync"
	"time"

	"github.com/adrianm/imagethat/core/drive"
	"github.com/adrianm/imagethat/core/xfer"
)

type driveDest struct {
	c      *drive.Client
	rootID string

	mu      sync.Mutex
	folders map[string]string // folder path under root → ID
	swept   map[string]bool   // folder IDs already swept for stale temps
}

// DriveDest writes plain files under the Drive folder rootID. A path's
// folders are found by name, and created by Put when missing. Drive allows
// two files with one name; a copy never makes a second one, and treats a
// name that is already taken twice as a conflict.
func DriveDest(c *drive.Client, rootID string) Dest {
	return &driveDest{c: c, rootID: rootID, folders: map[string]string{"": rootID}, swept: map[string]bool{}}
}

// DriveOpener reads one plain Drive file by ID, with ranged reads.
func DriveOpener(c *drive.Client, fileID string) xfer.Opener {
	return func() (xfer.Source, error) {
		f, _, err := c.Stat(context.Background(), fileID)
		if err != nil {
			return nil, err
		}
		return driveSource{c: c, id: fileID, size: f.Size}, nil
	}
}

type driveSource struct {
	c    *drive.Client
	id   string
	size int64
}

func (s driveSource) Size() int64  { return s.size }
func (s driveSource) Close() error { return nil }
func (s driveSource) ReadAt(p []byte, off int64) (int, error) {
	data, err := s.c.ReadRange(context.Background(), s.id, off, int64(len(p)))
	n := copy(p, data)
	if err == nil && n < len(p) {
		err = io.EOF
	}
	return n, err
}

func splitPath(p string) (dir, name string, err error) {
	clean := path.Clean("/" + p)
	if p == "" || strings.HasPrefix(p, "/") || clean == "/" || strings.Contains("/"+p+"/", "/../") {
		return "", "", &fs.PathError{Op: "copy", Path: p, Err: fs.ErrInvalid}
	}
	clean = strings.TrimPrefix(clean, "/")
	return strings.TrimPrefix(path.Dir("/"+clean), "/"), path.Base(clean), nil
}

// folder finds the folder at dir under root, creating the missing ones when
// create is set. Without create, a missing folder is fs.ErrNotExist.
func (d *driveDest) folder(ctx context.Context, dir string, create bool) (string, error) {
	d.mu.Lock()
	id, ok := d.folders[dir]
	d.mu.Unlock()
	if ok {
		return id, nil
	}
	parent, err := d.folder(ctx, strings.TrimPrefix(path.Dir("/"+dir), "/"), create)
	if err != nil {
		return "", err
	}
	name := path.Base(dir)
	found, err := d.c.FindAll(ctx, parent, name)
	if err != nil {
		return "", err
	}
	var folders []drive.File
	for _, f := range found {
		if f.IsFolder {
			folders = append(folders, f)
		}
	}
	switch {
	case len(folders) > 1:
		return "", fmt.Errorf("two folders called %s: %w", dir, ErrConflict)
	case len(folders) == 1:
		id = folders[0].ID
	case !create:
		return "", &fs.PathError{Op: "copy", Path: dir, Err: fs.ErrNotExist}
	default:
		f, err := d.c.CreateFolder(ctx, parent, name)
		if err != nil {
			return "", err
		}
		id = f.ID
	}
	d.mu.Lock()
	d.folders[dir] = id
	d.mu.Unlock()
	return id, nil
}

// file finds the one file at p.
func (d *driveDest) file(ctx context.Context, p string) (*drive.File, error) {
	dir, name, err := splitPath(p)
	if err != nil {
		return nil, err
	}
	parent, err := d.folder(ctx, dir, false)
	if err != nil {
		return nil, err
	}
	found, err := d.c.FindAll(ctx, parent, name)
	if err != nil {
		return nil, err
	}
	switch len(found) {
	case 0:
		return nil, &fs.PathError{Op: "copy", Path: p, Err: fs.ErrNotExist}
	case 1:
		return &found[0], nil
	default:
		return nil, fmt.Errorf("%d files called %s: %w", len(found), p, ErrConflict)
	}
}

func (d *driveDest) Put(ctx context.Context, p string, r io.Reader) (int64, error) {
	dir, name, err := splitPath(p)
	if err != nil {
		return 0, err
	}
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	parent, err := d.folder(ctx, dir, true)
	if err != nil {
		return 0, err
	}
	d.sweep(ctx, parent)
	if taken, err := d.c.FindAll(ctx, parent, name); err != nil {
		return 0, err
	} else if len(taken) > 0 {
		return 0, &fs.PathError{Op: "copy", Path: p, Err: fs.ErrExist}
	}

	// Upload under a temp name and rename at the end, so a half-done upload
	// never shows under the real name.
	rnd := make([]byte, 8)
	_, _ = rand.Read(rnd)
	tmpName := tempPrefix + hex.EncodeToString(rnd)
	up, err := d.c.NewUpload(ctx, parent, tmpName, mime.TypeByExtension(path.Ext(name)), "")
	if err != nil {
		return 0, err
	}
	n, err := io.Copy(up, ctxReader{ctx, r})
	if err != nil {
		up.Abort()
		return n, err
	}
	f, err := up.Finish()
	if err != nil {
		up.Abort()
		// The upload may have landed with its answer lost: look for it.
		d.removeByName(parent, tmpName)
		return n, err
	}
	// Another copy may have taken the name while this one uploaded.
	if taken, err := d.c.FindAll(ctx, parent, name); err != nil || len(taken) > 0 {
		_ = d.c.Delete(context.Background(), f.ID)
		if err != nil {
			return n, err
		}
		return n, &fs.PathError{Op: "copy", Path: p, Err: fs.ErrExist}
	}
	if _, err := d.c.Move(ctx, f.ID, "", "", name); err != nil {
		_ = d.c.Delete(context.Background(), f.ID)
		return n, err
	}
	return n, nil
}

// removeByName deletes a temp file found by its name, past the copy's
// context, which may be what ended the copy.
func (d *driveDest) removeByName(parent, name string) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if found, err := d.c.FindAll(ctx, parent, name); err == nil {
		for _, f := range found {
			_ = d.c.Delete(ctx, f.ID)
		}
	}
}

// sweep removes temp files a crash left in a folder, once per folder. Only
// ones untouched for a day go, so another device's upload is safe.
func (d *driveDest) sweep(ctx context.Context, folderID string) {
	d.mu.Lock()
	seen := d.swept[folderID]
	d.swept[folderID] = true
	d.mu.Unlock()
	if seen {
		return
	}
	files, err := d.c.List(ctx, folderID)
	if err != nil {
		return
	}
	for _, f := range files {
		if !strings.HasPrefix(f.Name, tempPrefix) {
			continue
		}
		if t, err := time.Parse(time.RFC3339Nano, f.ModifiedTime); err == nil && time.Since(t) > staleTempAge {
			_ = d.c.Delete(ctx, f.ID)
		}
	}
}

func (d *driveDest) Open(p string) xfer.Opener {
	return func() (xfer.Source, error) {
		f, err := d.file(context.Background(), p)
		if err != nil {
			return nil, err
		}
		return driveSource{c: d.c, id: f.ID, size: f.Size}, nil
	}
}

func (d *driveDest) Size(ctx context.Context, p string) (int64, error) {
	f, err := d.file(ctx, p)
	if err != nil {
		return 0, err
	}
	return f.Size, nil
}

func (d *driveDest) Remove(ctx context.Context, p string) error {
	f, err := d.file(ctx, p)
	if err != nil {
		return err
	}
	return d.c.Delete(ctx, f.ID)
}
