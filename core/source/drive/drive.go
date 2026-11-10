// Package drive is the source type for a Google Drive account. Paths are
// slash-separated names under My Drive; the Drive folder IDs behind them are
// resolved and remembered here.
package drive

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/adrianm/imagethat/core/cache"
	gdrive "github.com/adrianm/imagethat/core/drive"
	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// RefreshTokenKey is where the refresh token is kept through Host.
const RefreshTokenKey = "googleDrive/refreshToken"

// Type is the Google Drive source type.
type Type struct {
	// Ranges is the shared network cache. When set, file reads and vaults go
	// through it; the app sets it at start-up.
	Ranges *cache.Ranges

	// Endpoints lets tests point the client at a fake Drive.
	Endpoints func(*gdrive.Config)
}

// Default is the registered Google Drive type.
var Default = &Type{}

func init() { source.Register(Default) }

func (*Type) Info() source.TypeInfo {
	return source.TypeInfo{ID: "googleDrive", Name: "Google Drive", Icon: "externaldrive", Section: source.SectionGoogleDrive, Order: 1, SingleInstance: true}
}

func (*Type) Fields() []source.Field {
	return []source.Field{
		{ID: "clientID", Label: "Client ID", Kind: source.FieldText, Required: true},
		{ID: "clientSecret", Label: "Client secret", Kind: source.FieldPassword, Required: true},
		{ID: "signin", Label: "Sign in with Google", Kind: source.FieldSignIn},
	}
}

// Connect uses the saved refresh token, or signs in when there is none: it
// asks the host to open the Google page and waits for the browser to come
// back, then saves the new token.
func (t *Type) Connect(ctx context.Context, cfg source.Config, host source.Host) (source.Source, error) {
	token, err := host.SecretGet(RefreshTokenKey)
	if err != nil {
		return nil, err
	}
	dc := gdrive.Config{
		ClientID:     cfg.Values["clientID"],
		ClientSecret: cfg.Values["clientSecret"],
		RefreshToken: token,
	}
	if t.Endpoints != nil {
		t.Endpoints(&dc)
	}
	c := gdrive.New(dc)
	if token == "" {
		flow, err := c.StartSignIn()
		if err != nil {
			return nil, err
		}
		host.OpenURL(flow.URL)
		if err := flow.Wait(ctx); err != nil {
			return nil, err
		}
		if err := host.SecretSet(RefreshTokenKey, c.RefreshToken()); err != nil {
			return nil, err
		}
	}
	return &Source{c: c, ranges: t.Ranges, through: cache.NewThrough(t.Ranges), dirs: make(map[string][]node)}, nil
}

// Forget deletes the refresh token, so adding Drive again signs in afresh when
// the old token has stopped working.
func (*Type) Forget(host source.Host) error { return host.SecretDelete(RefreshTokenKey) }

// Source is one signed-in Drive account.
type Source struct {
	c       *gdrive.Client
	ranges  *cache.Ranges
	through *cache.Through

	mu   sync.Mutex
	dirs map[string][]node // folder ID -> its children, as last listed
}

var (
	_ source.Writer       = (*Source)(nil)
	_ source.VaultStorage = (*Source)(nil)
	_ source.Cacher       = (*Source)(nil)
	_ source.Thumbnailer  = (*Source)(nil)
	_ source.Aborter      = (*writer)(nil)
)

// node is a Drive file or folder under the name it has in a path.
type node struct {
	gdrive.File
	name   string // unique among its siblings
	parent string // folder ID
}

const rootID = "root"

func notExist(op, p string) error { return &fs.PathError{Op: op, Path: p, Err: fs.ErrNotExist} }

// children lists folder id, remembering the result. Drive allows two files
// with one name, which a path cannot tell apart, so the later one (by
// modification time, then ID, which does not change) is named "name (id)".
func (s *Source) children(ctx context.Context, id string, fresh bool) ([]node, error) {
	if !fresh {
		s.mu.Lock()
		kids, ok := s.dirs[id]
		s.mu.Unlock()
		if ok {
			return kids, nil
		}
	}
	files, err := s.c.List(ctx, id)
	if err != nil {
		return nil, err
	}
	sort.Slice(files, func(i, j int) bool {
		a, b := files[i], files[j]
		if a.Name != b.Name {
			return a.Name < b.Name
		}
		if a.ModifiedTime != b.ModifiedTime {
			return a.ModifiedTime < b.ModifiedTime
		}
		return a.ID < b.ID
	})
	kids := make([]node, len(files))
	for i, f := range files {
		name := f.Name
		if i > 0 && files[i-1].Name == f.Name {
			name = fmt.Sprintf("%s (%s)", f.Name, f.ID)
		}
		kids[i] = node{File: f, name: name, parent: id}
	}
	s.mu.Lock()
	s.dirs[id] = kids
	s.mu.Unlock()
	return kids, nil
}

func (s *Source) forget(folderID string) {
	s.mu.Lock()
	delete(s.dirs, folderID)
	s.mu.Unlock()
}

// resolve finds the file or folder at p. The root is a folder with ID "root".
func (s *Source) resolve(ctx context.Context, p string) (node, error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return node{}, err
	}
	cur := node{File: gdrive.File{ID: rootID, IsFolder: true}}
	if clean == "" {
		return cur, nil
	}
	for _, part := range strings.Split(clean, "/") {
		if !cur.IsFolder {
			return node{}, notExist("stat", p)
		}
		next, err := s.child(ctx, cur.ID, part)
		if err != nil {
			return node{}, err
		}
		if next == nil {
			return node{}, notExist("stat", p)
		}
		cur = *next
	}
	return cur, nil
}

// child finds name in folder id. A name missing from a remembered listing is
// looked for again, in case the folder changed elsewhere.
func (s *Source) child(ctx context.Context, id, name string) (*node, error) {
	for _, fresh := range []bool{false, true} {
		kids, err := s.children(ctx, id, fresh)
		if err != nil {
			return nil, err
		}
		for i := range kids {
			if kids[i].name == name {
				return &kids[i], nil
			}
		}
	}
	return nil, nil
}

// folderOf resolves p and requires a folder.
func (s *Source) folderOf(ctx context.Context, p string) (node, error) {
	n, err := s.resolve(ctx, p)
	if err != nil {
		return node{}, err
	}
	if !n.IsFolder {
		return node{}, fmt.Errorf("%w: %q is not a folder", vault.ErrInvalidPath, p)
	}
	return n, nil
}

// splitPath cleans p into its folder and file name. The name is "" for the root.
func splitPath(p string) (dir, name string, err error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return "", "", err
	}
	if i := strings.LastIndex(clean, "/"); i >= 0 {
		return clean[:i], clean[i+1:], nil
	}
	return "", clean, nil
}

func (s *Source) List(ctx context.Context, p string) ([]source.Entry, error) {
	dir, err := s.folderOf(ctx, p)
	if err != nil {
		return nil, err
	}
	kids, err := s.children(ctx, dir.ID, true)
	if err != nil {
		return nil, err
	}
	out := make([]source.Entry, 0, len(kids))
	for _, k := range kids {
		e := source.Entry{Name: k.name, Size: k.Size}
		if t, err := time.Parse(time.RFC3339Nano, k.ModifiedTime); err == nil {
			e.ModTime = t
		}
		if k.IsFolder {
			e.Kind, e.Size = source.KindDir, 0
		} else {
			e.Kind, e.ContentType = source.Classify(k.Name)
		}
		out = append(out, e)
	}
	return out, nil
}

// file resolves p to a file, not a folder.
func (s *Source) file(ctx context.Context, p string) (node, error) {
	n, err := s.resolve(ctx, p)
	if err != nil {
		return node{}, err
	}
	if n.IsFolder {
		return node{}, fmt.Errorf("%w: %q is a folder", vault.ErrInvalidPath, p)
	}
	return n, nil
}

// freshFile is file with its size, version and thumbnail link read from Drive
// now, because the remembered listing may predate a change made elsewhere.
func (s *Source) freshFile(ctx context.Context, p string) (node, error) {
	n, err := s.file(ctx, p)
	if err != nil {
		return node{}, err
	}
	f, _, err := s.c.Stat(ctx, n.ID)
	if err != nil {
		return node{}, err
	}
	n.File = *f
	return n, nil
}

func meta(f gdrive.File) cache.Meta {
	return cache.Meta{Key: f.ID, Version: f.ModifiedTime, Size: f.Size}
}

func (s *Source) Open(ctx context.Context, p string) (xfer.Source, error) {
	n, err := s.freshFile(ctx, p)
	if err != nil {
		return nil, err
	}
	return &remoteFile{s: s, f: n.File}, nil
}

func (*Source) Close() error { return nil }

// remoteFile reads one Drive file through the network cache.
type remoteFile struct {
	s *Source
	f gdrive.File
}

func (r *remoteFile) Size() int64  { return r.f.Size }
func (r *remoteFile) Close() error { return nil }

func (r *remoteFile) ReadAt(buf []byte, off int64) (int, error) {
	return r.s.through.ReadAt(meta(r.f), off, buf, func(ctx context.Context, off, n int64) ([]byte, error) {
		return r.s.c.ReadRange(ctx, r.f.ID, off, n)
	})
}

// mkdirAll returns the folder at p, making it and any missing parents.
func (s *Source) mkdirAll(ctx context.Context, p string) (node, error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return node{}, err
	}
	cur := node{File: gdrive.File{ID: rootID, IsFolder: true}}
	if clean == "" {
		return cur, nil
	}
	for _, part := range strings.Split(clean, "/") {
		next, err := s.child(ctx, cur.ID, part)
		if err != nil {
			return node{}, err
		}
		if next == nil {
			f, err := s.c.CreateFolder(ctx, cur.ID, part)
			if err != nil {
				return node{}, err
			}
			s.forget(cur.ID)
			next = &node{File: *f, name: part, parent: cur.ID}
		}
		if !next.IsFolder {
			return node{}, fmt.Errorf("%w: %q is not a folder", vault.ErrInvalidPath, part)
		}
		cur = *next
	}
	return cur, nil
}

// Create makes missing parent folders and returns a writer whose bytes stream
// to Drive. An existing file keeps its content until Close replaces it. ctx
// covers the whole upload, so it must outlive Close.
func (s *Source) Create(ctx context.Context, p string) (io.WriteCloser, error) {
	dirPath, name, err := splitPath(p)
	if err != nil {
		return nil, err
	}
	if name == "" {
		return nil, fmt.Errorf("%w: no file name", vault.ErrInvalidPath)
	}
	dir, err := s.mkdirAll(ctx, dirPath)
	if err != nil {
		return nil, err
	}
	updateID := ""
	if old, err := s.child(ctx, dir.ID, name); err != nil {
		return nil, err
	} else if old != nil {
		if old.IsFolder {
			return nil, fmt.Errorf("%w: %q is a folder", vault.ErrExists, p)
		}
		updateID = old.ID
	}
	_, ct := source.Classify(name)
	up, err := s.c.NewUpload(ctx, dir.ID, name, ct, updateID)
	if err != nil {
		return nil, err
	}
	return &writer{s: s, up: up, folderID: dir.ID, replaced: updateID}, nil
}

type writer struct {
	s        *Source
	up       *gdrive.Upload
	folderID string
	replaced string // ID of the file being overwritten, if any

	once sync.Once
	err  error // the result of whichever of Close or Abort ran first
}

func (w *writer) Write(p []byte) (int, error) { return w.up.Write(p) }

func (w *writer) Close() error {
	w.once.Do(func() {
		if _, err := w.up.Finish(); err != nil {
			w.up.Abort()
			w.err = err
			return
		}
		if w.replaced != "" {
			w.s.through.Drop(w.replaced)
		}
		w.s.forget(w.folderID)
	})
	return w.err
}

// Abort drops the upload; Drive keeps whatever was there before.
func (w *writer) Abort() error {
	w.once.Do(func() { w.up.Abort() })
	return w.err
}

func (s *Source) Mkdir(ctx context.Context, p string) error {
	dirPath, name, err := splitPath(p)
	if err != nil {
		return err
	}
	if name == "" {
		return fmt.Errorf("%w: no folder name", vault.ErrInvalidPath)
	}
	dir, err := s.folderOf(ctx, dirPath)
	if err != nil {
		return err
	}
	if existing, err := s.child(ctx, dir.ID, name); err != nil {
		return err
	} else if existing != nil {
		return &fs.PathError{Op: "mkdir", Path: p, Err: fs.ErrExist}
	}
	if _, err := s.c.CreateFolder(ctx, dir.ID, name); err != nil {
		return err
	}
	s.forget(dir.ID)
	return nil
}

func (s *Source) Delete(ctx context.Context, p string) error {
	n, err := s.resolve(ctx, p)
	if err != nil {
		return err
	}
	if n.ID == rootID {
		return fmt.Errorf("%w: cannot delete the root", vault.ErrInvalidPath)
	}
	if err := s.c.Delete(ctx, n.ID); err != nil {
		return err
	}
	s.through.Drop(n.ID)
	s.forget(n.parent)
	s.forget(n.ID)
	return nil
}

func (s *Source) Rename(ctx context.Context, from, to string) error {
	src, err := s.resolve(ctx, from)
	if err != nil {
		return err
	}
	if src.ID == rootID {
		return fmt.Errorf("%w: cannot rename the root", vault.ErrInvalidPath)
	}
	dirPath, name, err := splitPath(to)
	if err != nil {
		return err
	}
	if name == "" {
		return fmt.Errorf("%w: no name", vault.ErrInvalidPath)
	}
	dst, err := s.folderOf(ctx, dirPath)
	if err != nil {
		return err
	}
	if existing, err := s.child(ctx, dst.ID, name); err != nil {
		return err
	} else if existing != nil {
		return &fs.PathError{Op: "rename", Path: to, Err: fs.ErrExist}
	}
	if _, err := s.c.Move(ctx, src.ID, src.parent, dst.ID, name); err != nil {
		return err
	}
	s.forget(src.parent)
	s.forget(dst.ID)
	return nil
}

// VaultFS is the storage for the vault in Drive folder root.
func (s *Source) VaultFS(root string) (vault.VFS, error) {
	dir, err := s.folderOf(context.Background(), root)
	if err != nil {
		return nil, err
	}
	return gdrive.NewVaultFS(s.c, dir.ID, s.ranges), nil
}

// VaultKey is "gdrive://" and the vault folder's Drive ID, which is where the
// saved password for a Drive vault is already stored. It is "" when the
// folder cannot be found.
func (s *Source) VaultKey(root string) string {
	dir, err := s.folderOf(context.Background(), root)
	if err != nil {
		return ""
	}
	return "gdrive://" + dir.ID
}

var errNoCache = errors.New("drive: no file cache configured")

func (s *Source) Cache(ctx context.Context, p string, opts xfer.Options) error {
	if s.ranges == nil {
		return errNoCache
	}
	n, err := s.freshFile(ctx, p)
	if err != nil {
		return err
	}
	return s.through.Pin(meta(n.File), func() error {
		r := xfer.NewReader(ctx, func() (xfer.Source, error) { return &remoteFile{s: s, f: n.File}, nil }, opts)
		defer r.Close()
		_, err := io.Copy(io.Discard, r)
		return err
	})
}

// CanCache reports whether there is a store to keep files in.
func (s *Source) CanCache() bool { return s.ranges != nil }

func (s *Source) IsCached(p string) bool {
	n, err := s.freshFile(context.Background(), p)
	return err == nil && s.through.Complete(meta(n.File))
}

func (s *Source) Uncache(p string) error {
	n, err := s.file(context.Background(), p)
	if err != nil {
		return err
	}
	s.through.Drop(n.ID)
	return nil
}

func (s *Source) CachedFractions(p string) [][2]float64 {
	n, err := s.freshFile(context.Background(), p)
	if err != nil {
		return nil
	}
	return s.through.Fractions(meta(n.File))
}

// prefetchChunk is how much one prefetch read asks for.
const prefetchChunk = 1 << 20

// Prefetch reads the first head and last tail bytes through the cache, so
// they are on disk before the file is opened. Without a cache it does nothing.
func (s *Source) Prefetch(ctx context.Context, p string, head, tail int64) error {
	if s.ranges == nil {
		return nil
	}
	n, err := s.freshFile(ctx, p)
	if err != nil {
		return err
	}
	f := &remoteFile{s: s, f: n.File}
	read := func(from, to int64) error {
		buf := make([]byte, prefetchChunk)
		for off := from; off < to; off += prefetchChunk {
			if err := ctx.Err(); err != nil {
				return err
			}
			size := min(int64(prefetchChunk), to-off)
			if _, err := f.ReadAt(buf[:size], off); err != nil && !errors.Is(err, io.EOF) {
				return err
			}
		}
		return nil
	}
	headEnd := min(head, f.Size())
	if err := read(0, headEnd); err != nil {
		return err
	}
	return read(max(headEnd, f.Size()-tail), f.Size())
}

// Thumbnail is Drive's own preview of the file, which is cheaper than reading
// the whole file. Drive's thumbnail links expire after a few hours, so when
// the remembered link is refused the file's folder is listed again and the
// new link is tried once.
func (s *Source) Thumbnail(ctx context.Context, p string, maxEdge int) ([]byte, error) {
	n, err := s.file(ctx, p)
	if err != nil {
		return nil, err
	}
	b, err := s.c.Thumbnail(ctx, n.ThumbnailLink, maxEdge)
	var he *gdrive.HTTPError
	if !errors.As(err, &he) || (he.Status != http.StatusUnauthorized && he.Status != http.StatusForbidden && he.Status != http.StatusNotFound) {
		return b, err
	}
	s.forget(n.parent)
	n, err = s.file(ctx, p)
	if err != nil {
		return nil, err
	}
	return s.c.Thumbnail(ctx, n.ThumbnailLink, maxEdge)
}
