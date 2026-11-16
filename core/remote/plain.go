package remote

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"path"
	"sync"

	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// PlainVault is a vault on a server-decrypt server: the server holds the key
// and this side sends and receives plaintext. Unlike OpenVault, unlocking
// sends the vault password to the server, which is what that mode means. The
// password stays in memory, to unlock again when the server locks an idle
// session.
type PlainVault struct {
	c  *Client
	id string

	mu       sync.Mutex
	password string // "" once locked
}

// UnlockVault unlocks a vault on a server-decrypt server.
func (c *Client) UnlockVault(ctx context.Context, vaultID, password string) (*PlainVault, error) {
	v := &PlainVault{c: c, id: vaultID, password: password}
	if err := v.unlock(ctx); err != nil {
		return nil, err
	}
	return v, nil
}

func (v *PlainVault) endpoint(op string, query url.Values) string {
	return v.c.endpoint("/api/vaults/"+url.PathEscape(v.id)+"/"+op, query)
}

func (v *PlainVault) unlock(ctx context.Context) error {
	v.mu.Lock()
	password := v.password
	v.mu.Unlock()
	if password == "" {
		return ErrLocked
	}
	body, _ := json.Marshal(map[string]string{"password": password})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, v.endpoint("unlock", nil), bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := v.c.hc.Do(req)
	if err != nil {
		return wrapTransport(err)
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusOK:
		return nil
	case http.StatusUnauthorized:
		return ErrWrongPassword
	case http.StatusNotFound:
		return ErrNotFound
	default:
		return status(resp, "unlock", v.id)
	}
}

// do sends a request, unlocking again once if the server has locked the
// vault (its idle timeout).
func (v *PlainVault) do(ctx context.Context, build func() (*http.Request, error)) (*http.Response, error) {
	for attempt := 0; ; attempt++ {
		req, err := build()
		if err != nil {
			return nil, err
		}
		resp, err := v.c.hc.Do(req.WithContext(ctx))
		if err != nil {
			return nil, wrapTransport(err)
		}
		if resp.StatusCode != http.StatusUnauthorized || attempt > 0 {
			return resp, nil
		}
		resp.Body.Close()
		if err := v.unlock(ctx); errors.Is(err, ErrLocked) {
			return nil, ErrLocked
		} else if err != nil {
			return nil, fmt.Errorf("%w: unlock again failed: %v", ErrLocked, err)
		}
	}
}

func (v *PlainVault) list(ctx context.Context, dir string) ([]vault.Entry, error) {
	resp, err := v.do(ctx, func() (*http.Request, error) {
		return http.NewRequest(http.MethodGet, v.endpoint("list", url.Values{"path": {dir}}), nil)
	})
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, status(resp, "list", dir)
	}
	var body struct {
		Entries []vault.Entry `json:"entries"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64<<20)).Decode(&body); err != nil {
		return nil, fmt.Errorf("remote: list %s: %w", dir, err)
	}
	return body.Entries, nil
}

// Lock locks the vault on the server and forgets the password, so no later
// request unlocks it again: each then fails with ErrLocked.
func (v *PlainVault) Lock(ctx context.Context) error {
	v.mu.Lock()
	v.password = ""
	v.mu.Unlock()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, v.endpoint("lock", nil), nil)
	if err != nil {
		return err
	}
	resp, err := v.c.hc.Do(req)
	if err != nil {
		return wrapTransport(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusUnauthorized {
		return status(resp, "lock", v.id)
	}
	return nil
}

// FileSize is the size of the file at p, or fs.ErrNotExist.
func (v *PlainVault) FileSize(ctx context.Context, p string) (int64, error) {
	dir, name := path.Split(path.Clean("/" + p))
	entries, err := v.list(ctx, path.Clean(dir)[1:])
	if err != nil {
		return 0, err
	}
	for _, e := range entries {
		if e.Name == name && !e.IsDir {
			return e.Size, nil
		}
	}
	return 0, &fs.PathError{Op: "stat", Path: p, Err: fs.ErrNotExist}
}

// Upload streams r into a new file called name in dir. The server commits
// it only when the whole body arrived, and refuses an existing name
// (fs.ErrExist). A read error from r breaks the upload off, so nothing
// short is ever committed.
func (v *PlainVault) Upload(ctx context.Context, dir, name string, r io.Reader) (int64, error) {
	// A streamed body cannot be sent twice, so make sure the session is
	// unlocked first, with a request that can be.
	if _, err := v.list(ctx, dir); err != nil {
		return 0, err
	}
	p := path.Join(dir, name)
	up, err := v.c.startUpload(ctx, http.MethodPost, v.endpoint("upload", url.Values{"path": {dir}, "name": {name}}),
		func(resp *http.Response) error {
			if resp.StatusCode != http.StatusOK {
				return status(resp, "upload", p)
			}
			return nil
		})
	if err != nil {
		return 0, err
	}
	n, err := io.Copy(up, r)
	if err != nil {
		up.Abort(err)
		return n, err
	}
	return n, up.Close()
}

// Remove deletes the file at p.
func (v *PlainVault) Remove(ctx context.Context, p string) error {
	resp, err := v.do(ctx, func() (*http.Request, error) {
		return http.NewRequest(http.MethodDelete, v.endpoint("entry", url.Values{"path": {p}}), nil)
	})
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return status(resp, "delete", p)
	}
	return nil
}

// Opener reads the file at p with ranged requests.
func (v *PlainVault) Opener(p string) xfer.Opener {
	return func() (xfer.Source, error) {
		size, err := v.FileSize(context.Background(), p)
		if err != nil {
			return nil, err
		}
		return plainSource{v: v, path: p, size: size}, nil
	}
}

type plainSource struct {
	v    *PlainVault
	path string
	size int64
}

func (s plainSource) Size() int64  { return s.size }
func (s plainSource) Close() error { return nil }

func (s plainSource) ReadAt(b []byte, off int64) (int, error) {
	if len(b) == 0 {
		return 0, nil
	}
	if off >= s.size {
		return 0, io.EOF
	}
	resp, err := s.v.do(context.Background(), func() (*http.Request, error) {
		req, err := http.NewRequest(http.MethodGet, s.v.endpoint("file", url.Values{"path": {s.path}}), nil)
		if err == nil {
			req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", off, off+int64(len(b))-1))
		}
		return req, err
	})
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusPartialContent:
	case http.StatusOK:
		// No range support on the other end: skip to the offset.
		if _, err := io.CopyN(io.Discard, resp.Body, off); err != nil {
			return 0, fmt.Errorf("remote: read %s: %w", s.path, err)
		}
	case http.StatusRequestedRangeNotSatisfiable:
		return 0, io.EOF
	default:
		return 0, status(resp, "read", s.path)
	}
	n, err := io.ReadFull(resp.Body, b)
	if n > 0 {
		// What arrived counts; a cut-off rest is read again from here.
		if off+int64(n) >= s.size {
			return n, io.EOF
		}
		return n, nil
	}
	if errors.Is(err, io.EOF) {
		return 0, io.EOF
	}
	return 0, fmt.Errorf("remote: read %s: %w", s.path, err)
}
