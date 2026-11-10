package remote

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path"
	"sync"

	"github.com/adrianm/imagethat/core/vault"
)

// A server-decrypt server unlocks vaults itself and serves plaintext. The
// vault password goes to the server; what comes back is decrypted bytes,
// which this side keeps in memory only. Unlike the ciphertext endpoints, none
// of this is cached.

// PlainVault is a vault unlocked on a server-decrypt server. When the server
// locks it after its idle timeout, the next call unlocks it again with the
// password held here, in memory.
type PlainVault struct {
	c        *Client
	vaultID  string
	password string

	mu     sync.Mutex
	closed bool
}

// UnlockPlain asks a server-decrypt server to unlock a vault.
func (c *Client) UnlockPlain(ctx context.Context, vaultID, password string) (*PlainVault, error) {
	p := &PlainVault{c: c, vaultID: vaultID, password: password}
	if err := p.unlock(ctx); err != nil {
		return nil, err
	}
	return p, nil
}

func (p *PlainVault) endpoint(op string, query url.Values) string {
	return p.c.endpoint("/api/vaults/"+url.PathEscape(p.vaultID)+"/"+op, query)
}

func (p *PlainVault) unlock(ctx context.Context) error {
	p.mu.Lock()
	password := p.password
	p.mu.Unlock()
	body, _ := json.Marshal(map[string]string{"password": password})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, p.endpoint("unlock", nil), bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := p.c.hc.Do(req)
	if err != nil {
		return wrapTransport(err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<20))
	switch resp.StatusCode {
	case http.StatusOK:
		return nil
	case http.StatusUnauthorized:
		return ErrWrongPassword
	case http.StatusNotFound:
		return ErrNotFound
	default:
		return fmt.Errorf("remote: unlock: HTTP %d", resp.StatusCode)
	}
}

// do sends a request, unlocking the vault again once if the server has
// locked it. client is hc, or stream for a body that is not replayable.
func (p *PlainVault) do(client *http.Client, replay bool, build func() (*http.Request, error)) (*http.Response, error) {
	for attempt := 0; ; attempt++ {
		// A vault this side has locked stays locked: no unlocking it again.
		if p.isClosed() {
			return nil, fmt.Errorf("%w: the vault was locked", ErrLocked)
		}
		req, err := build()
		if err != nil {
			return nil, err
		}
		resp, err := client.Do(req)
		if err != nil {
			return nil, wrapTransport(err)
		}
		if resp.StatusCode != http.StatusUnauthorized || attempt > 0 || !replay {
			return resp, nil
		}
		resp.Body.Close()
		if err := p.unlock(req.Context()); err != nil {
			if errors.Is(err, ErrWrongPassword) {
				return nil, err
			}
			return nil, fmt.Errorf("%w: unlocking again failed: %v", ErrLocked, err)
		}
	}
}

func (p *PlainVault) isClosed() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.closed
}

func (p *PlainVault) get(method, op, path string, query url.Values, header http.Header) (*http.Response, error) {
	q := url.Values{"path": {path}}
	for k, v := range query {
		q[k] = v
	}
	return p.do(p.c.hc, true, func() (*http.Request, error) {
		req, err := http.NewRequest(method, p.endpoint(op, q), nil)
		if err != nil {
			return nil, err
		}
		for k, v := range header {
			req.Header[k] = v
		}
		return req, nil
	})
}

func (p *PlainVault) postJSON(op, errPath string, body any) error {
	data, _ := json.Marshal(body)
	resp, err := p.do(p.c.hc, true, func() (*http.Request, error) {
		req, err := http.NewRequest(http.MethodPost, p.endpoint(op, nil), bytes.NewReader(data))
		if err != nil {
			return nil, err
		}
		req.Header.Set("Content-Type", "application/json")
		return req, nil
	})
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return status(resp, op, errPath)
	}
	return nil
}

// ListDir lists a decrypted directory.
func (p *PlainVault) ListDir(path string) ([]vault.DirEntry, error) {
	resp, err := p.get(http.MethodGet, "list", path, nil, nil)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, status(resp, "list", path)
	}
	var body struct {
		Entries []struct {
			Name  string `json:"name"`
			IsDir bool   `json:"isDir"`
			Size  int64  `json:"size"`
		} `json:"entries"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64<<20)).Decode(&body); err != nil {
		return nil, fmt.Errorf("remote: list %s: %w", path, err)
	}
	out := make([]vault.DirEntry, len(body.Entries))
	for i, e := range body.Entries {
		out[i] = vault.DirEntry{Name: e.Name, IsDir: e.IsDir, Size: e.Size}
	}
	return out, nil
}

// FileSize is a file's plaintext size.
func (p *PlainVault) FileSize(path string) (int64, error) {
	resp, err := p.get(http.MethodHead, "file", path, nil, nil)
	if err != nil {
		return 0, err
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return 0, status(resp, "stat", path)
	}
	if resp.ContentLength < 0 {
		return 0, fmt.Errorf("remote: no size for %s", path)
	}
	return resp.ContentLength, nil
}

// ReadAt fetches one plaintext byte range. A short result at the end of the
// file comes with io.EOF, as io.ReaderAt requires.
func (p *PlainVault) ReadAt(path string, off int64, buf []byte) (int, error) {
	if len(buf) == 0 {
		return 0, nil
	}
	h := http.Header{"Range": {fmt.Sprintf("bytes=%d-%d", off, off+int64(len(buf))-1)}}
	resp, err := p.get(http.MethodGet, "file", path, nil, h)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusPartialContent:
	case http.StatusRequestedRangeNotSatisfiable:
		return 0, io.EOF
	case http.StatusOK:
		// The server sent the whole file; skip to the offset.
		if _, err := io.CopyN(io.Discard, resp.Body, off); err != nil {
			return 0, io.EOF
		}
	default:
		return 0, status(resp, "read", path)
	}
	n, err := io.ReadFull(resp.Body, buf)
	if errors.Is(err, io.ErrUnexpectedEOF) || (errors.Is(err, io.EOF) && n == 0) {
		return n, io.EOF
	}
	return n, err
}

// Mkdir makes one directory; its parent must exist.
func (p *PlainVault) Mkdir(path string) error {
	return p.postJSON("mkdir", path, map[string]string{"path": path})
}

// Move renames a file or directory to the full path to.
func (p *PlainVault) Move(from, to string) error {
	return p.postJSON("move", from, map[string]string{"from": from, "to": to})
}

// Remove deletes a file, or a directory with everything in it.
func (p *PlainVault) Remove(path string) error {
	resp, err := p.get(http.MethodDelete, "entry", path, nil, nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return status(resp, "delete", path)
	}
	return nil
}

// CreateTemp starts a streamed upload into dir under a hidden random name,
// and returns the writer and that name's path. The server refuses to
// overwrite, so the caller moves the file into place after Close. Nothing is
// buffered whole. The body cannot be sent twice, so unlike the other calls
// this one does not unlock again after a 401: list dir first to be sure the
// vault is unlocked.
func (p *PlainVault) CreateTemp(dir string) (io.WriteCloser, string, error) {
	rnd := make([]byte, 8)
	_, _ = rand.Read(rnd)
	name := ".imagethat-upload-" + hex.EncodeToString(rnd)
	pr, pw := io.Pipe()
	req, err := http.NewRequest(http.MethodPost, p.endpoint("upload", url.Values{"path": {dir}, "name": {name}}), pr)
	if err != nil {
		return nil, "", err
	}
	req.Header.Set("Content-Type", "application/octet-stream")
	full := path.Join(dir, name)
	up := &rawUpload{pw: pw, done: make(chan error, 1)}
	go func() {
		resp, err := p.do(p.c.stream, false, func() (*http.Request, error) { return req, nil })
		if err == nil {
			_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<20))
			resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				err = status(resp, "upload", full)
			}
		}
		pr.CloseWithError(fmt.Errorf("remote: upload ended: %w", orClosed(err)))
		up.done <- err
	}()
	return up, full, nil
}

// Close locks the vault on the server. It is safe to call twice.
func (p *PlainVault) Close() error {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil
	}
	p.closed = true
	p.password = "" // so nothing can unlock the vault again
	p.mu.Unlock()
	req, err := http.NewRequest(http.MethodPost, p.endpoint("lock", nil), nil)
	if err != nil {
		return err
	}
	resp, err := p.c.hc.Do(req)
	if err != nil {
		return wrapTransport(err)
	}
	resp.Body.Close()
	return nil
}
