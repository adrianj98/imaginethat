package source

import (
	"context"
	"errors"
	"fmt"
	"io"
	"path"
	"strings"
	"sync"

	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

const vaultConfName = "gocryptfs.conf"

// MarkVaultRoots sets VaultRoot on each directory entry of dir that holds a
// gocryptfs vault, for a source that offers VaultStorage. Other sources get
// their entries back unchanged. The input slice is not modified.
func MarkVaultRoots(ctx context.Context, s Source, dir string, entries []Entry) []Entry {
	vs, ok := s.(VaultStorage)
	if !ok {
		return entries
	}
	out := make([]Entry, len(entries))
	copy(out, entries)
	for i, e := range out {
		if ctx.Err() != nil {
			break
		}
		if e.Kind != KindDir || e.VaultRoot {
			continue
		}
		fs, err := vs.VaultFS(path.Join(dir, e.Name))
		if err != nil {
			continue
		}
		_, err = fs.FileSize(vaultConfName)
		out[i].VaultRoot = err == nil
	}
	return out
}

// Unlock opens the vault at root in s and returns it as a Source of its own.
// A source that implements Unlocker does it itself.
// The vault is writable only when s's storage for it is, and always passes
// caching through to the storage. Closing it ends the session, not s.
func Unlock(ctx context.Context, s Source, root, password string) (Source, error) {
	if u, ok := s.(Unlocker); ok {
		return u.Unlock(ctx, root, password)
	}
	vs, ok := s.(VaultStorage)
	if !ok {
		return nil, fmt.Errorf("%w: this source cannot hold a vault", vault.ErrInvalidPath)
	}
	fs, err := vs.VaultFS(root)
	if err != nil {
		return nil, err
	}
	sess, err := vault.Open(fs, password)
	if err != nil {
		return nil, err
	}
	v := &vaultSource{sess: sess}
	if _, ok := fs.(vault.WriteVFS); ok {
		return &writableVault{v}, nil
	}
	return v, nil
}

type vaultSource struct {
	sess *vault.Session
}

var (
	_ Cacher       = (*vaultSource)(nil)
	_ CacheSupport = (*vaultSource)(nil)
	_ Writer       = (*writableVault)(nil)
)

func (v *vaultSource) List(_ context.Context, p string) ([]Entry, error) {
	des, err := v.sess.ListDir(p)
	if err != nil {
		return nil, err
	}
	out := make([]Entry, 0, len(des))
	for _, de := range des {
		e := Entry{Name: de.Name}
		if de.IsDir {
			e.Kind = KindDir
		} else {
			e.Size = de.Size
			e.Kind, e.ContentType = Classify(de.Name)
		}
		out = append(out, e)
	}
	return out, nil
}

func (v *vaultSource) Open(_ context.Context, p string) (xfer.Source, error) {
	return v.sess.Open(p)
}

func (v *vaultSource) Close() error { return v.sess.Close() }

func (v *vaultSource) Cache(ctx context.Context, p string, opts xfer.Options) error {
	return v.sess.CacheFile(ctx, p, opts)
}
func (v *vaultSource) CanCache() bool                        { return v.sess.CanCache() }
func (v *vaultSource) IsCached(p string) bool                { return v.sess.IsCached(p) }
func (v *vaultSource) Uncache(p string) error                { return v.sess.Uncache(p) }
func (v *vaultSource) CachedFractions(p string) [][2]float64 { return v.sess.CachedFractions(p) }
func (v *vaultSource) Prefetch(ctx context.Context, p string, head, tail int64) error {
	return v.sess.Prefetch(ctx, p, head, tail)
}

// writableVault is a vault over storage that can be written.
type writableVault struct{ *vaultSource }

func (v *writableVault) Mkdir(_ context.Context, p string) error { return v.sess.Mkdir(p) }

func (v *writableVault) Delete(_ context.Context, p string) error { return v.sess.Remove(p) }

func (v *writableVault) Rename(_ context.Context, from, to string) error {
	return v.sess.Move(from, to)
}

// prepare cleans p and makes the file's missing parent folders.
func (v *writableVault) prepare(p string) (string, error) {
	clean, err := vault.CleanPath(p)
	if err != nil {
		return "", err
	}
	if clean == "" {
		return "", fmt.Errorf("%w: no file name", vault.ErrInvalidPath)
	}
	dir := ""
	for _, part := range strings.Split(path.Dir(clean), "/") {
		if part == "." {
			break
		}
		dir = path.Join(dir, part)
		if err := v.sess.Mkdir(dir); err != nil && !errors.Is(err, vault.ErrExists) {
			return "", err
		}
	}
	return clean, nil
}

// copyIn copies the file open yields into the vault at p, encrypting as it
// streams, with retries and resume (see vault.Session.CopyIn).
func (v *writableVault) copyIn(ctx context.Context, p string, open xfer.Opener, opts xfer.Options) (int64, error) {
	clean, err := v.prepare(p)
	if err != nil {
		return 0, err
	}
	return v.sess.CopyIn(ctx, clean, open, opts)
}

// session is the vault session behind a source made by Unlock.
func (v *vaultSource) session() *vault.Session { return v.sess }

// Create makes the file's missing parent folders, then returns a writer whose
// bytes are encrypted as they arrive and streamed to the storage. Nothing
// decrypted is buffered whole or written anywhere.
func (v *writableVault) Create(ctx context.Context, p string) (io.WriteCloser, error) {
	clean, err := v.prepare(p)
	if err != nil {
		return nil, err
	}
	pr, pw := io.Pipe()
	w := &vaultWriter{pw: pw, done: make(chan error, 1)}
	go func() {
		_, err := v.sess.Replace(clean, &ctxReader{ctx: ctx, r: pr})
		pr.CloseWithError(err) // a failed write must fail the writer, not block it
		w.done <- err
	}()
	return w, nil
}

// errAborted is what the encrypting goroutine sees when the write is aborted.
var errAborted = errors.New("source: write aborted")

type vaultWriter struct {
	pw   *io.PipeWriter
	done chan error
	once sync.Once
	err  error // the result of whichever of Close or Abort ran first
}

var _ Aborter = (*vaultWriter)(nil)

func (w *vaultWriter) Write(b []byte) (int, error) { return w.pw.Write(b) }

// Close ends the data and waits for the encrypted file to be committed. After
// Close or Abort has run, it returns that first result.
func (w *vaultWriter) Close() error {
	w.once.Do(func() {
		w.pw.Close()
		w.err = <-w.done
	})
	return w.err
}

// Abort stops the write; the session removes its temp file and nothing
// appears under the final name, and an existing file is left as it was. After
// Close or Abort has run, it returns that first result.
func (w *vaultWriter) Abort() error {
	w.once.Do(func() {
		w.pw.CloseWithError(errAborted)
		if err := <-w.done; err != nil && !errors.Is(err, errAborted) {
			w.err = err
		}
	})
	return w.err
}

// ctxReader fails reads once ctx is done, which cancels an encrypt in flight.
type ctxReader struct {
	ctx context.Context
	r   io.Reader
}

func (c *ctxReader) Read(b []byte) (int, error) {
	if err := c.ctx.Err(); err != nil {
		return 0, err
	}
	return c.r.Read(b)
}
