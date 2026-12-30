// Package remote opens a vault served by an imagethat-web server in
// ciphertext mode: the server sends the vault's gocryptfs files as they are
// on disk (its /raw endpoints) and decryption happens here, with the
// password the client already holds. What crosses the network and anything a
// client caches is ciphertext, exactly as for a vault in Google Drive.
//
// Only client-decrypt servers are supported: the client logs in with the
// server's access password (Login) and unlocks the vault locally, so the
// server never sees a vault password. This package never sends one; a
// server-decrypt server, which wants the vault password at /unlock, cannot
// be opened here.
package remote

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// Errors a caller can tell apart with errors.Is.
var (
	// ErrWrongPassword means the vault password is wrong.
	ErrWrongPassword = errors.New("remote: wrong password")
	// ErrLocked means the client is not logged in to the server, or its
	// session expired and logging in again did not help.
	ErrLocked = errors.New("remote: not logged in to the server")
	// ErrLoginRequired means a vault was opened before Login. It is an
	// ErrLocked.
	ErrLoginRequired = fmt.Errorf("%w: log in with the server's access password first", ErrLocked)
	// ErrNotFound means the server has no such vault or path.
	ErrNotFound = errors.New("remote: not found")
	// ErrCertMismatch means the server's certificate is not the pinned one.
	ErrCertMismatch = errors.New("remote: server certificate does not match the pinned fingerprint")
	// ErrWrongAccessPassword means a client-decrypt server refused its
	// access password.
	ErrWrongAccessPassword = errors.New("remote: wrong server access password")
	// ErrNotClientDecrypt means Login was tried on a server-decrypt server.
	ErrNotClientDecrypt = errors.New("remote: the server is not in client-decrypt mode")
	// ErrServerCantWrite: the server has no endpoint for this write, so it
	// predates client-decrypt writes (imagethat-web v0.6.0). It counts as a
	// read-only backend.
	ErrServerCantWrite = fmt.Errorf("%w: the server doesn't accept changes; update imagethat-web to v0.6.0 or later", vault.ErrReadOnlyBackend)
)

// Server modes, as reported by Info.
const (
	ModeServerDecrypt = "server-decrypt"
	ModeClientDecrypt = "client-decrypt"
)

// Options configures a Client.
type Options struct {
	// PinnedSHA256 is the lowercase hex SHA-256 of the server's leaf
	// certificate, for self-signed servers. Empty uses the system trust store.
	PinnedSHA256 string
	// Timeout bounds one request. Default 60s.
	Timeout time.Duration
	// Transport overrides the HTTP transport, for tests.
	Transport http.RoundTripper
}

// Client talks to one imagethat-web server. Its session cookie and the
// access password it logs in again with live in memory only.
type Client struct {
	base *url.URL
	hc   *http.Client
	// stream sends streamed uploads: same cookies and transport as hc, but
	// no overall timeout, since a large file over a slow link takes as long
	// as it takes.
	stream *http.Client
	// idle is how long a streamed upload may stand still (Options.Timeout).
	idle time.Duration

	mu sync.Mutex
	// accessPassword is set by Login (client-decrypt servers), for logging in
	// again after the server's idle timeout.
	accessPassword string
}

// New returns a client for the server at baseURL (e.g. https://nas:8347).
func New(baseURL string, opts Options) (*Client, error) {
	u, err := url.Parse(strings.TrimRight(baseURL, "/"))
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return nil, fmt.Errorf("remote: invalid server URL %q", baseURL)
	}
	jar, err := cookiejar.New(nil)
	if err != nil {
		return nil, err
	}
	if opts.Timeout <= 0 {
		opts.Timeout = 60 * time.Second
	}
	rt := opts.Transport
	if rt == nil {
		t := http.DefaultTransport.(*http.Transport).Clone()
		if pin := strings.ToLower(strings.ReplaceAll(opts.PinnedSHA256, ":", "")); pin != "" {
			t.TLSClientConfig = pinnedTLS(pin)
		}
		rt = t
	}
	return &Client{
		base:   u,
		hc:     &http.Client{Jar: jar, Timeout: opts.Timeout, Transport: rt},
		stream: &http.Client{Jar: jar, Transport: rt},
		idle:   opts.Timeout,
	}, nil
}

// pinnedTLS trusts exactly the certificate whose SHA-256 is pin, the way the
// Android app pins a self-signed server.
func pinnedTLS(pin string) *tls.Config {
	return &tls.Config{
		InsecureSkipVerify: true, // replaced by the fingerprint check below
		VerifyPeerCertificate: func(raw [][]byte, _ [][]*x509.Certificate) error {
			if len(raw) == 0 {
				return ErrCertMismatch
			}
			sum := sha256.Sum256(raw[0])
			if hex.EncodeToString(sum[:]) != pin {
				return ErrCertMismatch
			}
			return nil
		},
	}
}

func (c *Client) endpoint(path string, query url.Values) string {
	u := *c.base
	u.Path = c.base.Path + path
	u.RawQuery = query.Encode()
	return u.String()
}

// Info reports the server's mode, ModeServerDecrypt or ModeClientDecrypt.
// Servers older than the mode switch have no /api/info and are
// server-decrypt.
func (c *Client) Info(ctx context.Context) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.endpoint("/api/info", nil), nil)
	if err != nil {
		return "", err
	}
	resp, err := c.hc.Do(req)
	if err != nil {
		return "", wrapTransport(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return ModeServerDecrypt, nil
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("remote: info: HTTP %d", resp.StatusCode)
	}
	var body struct {
		Mode string `json:"mode"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&body); err != nil {
		return "", fmt.Errorf("remote: info: %w", err)
	}
	if body.Mode == "" {
		return ModeServerDecrypt, nil
	}
	return body.Mode, nil
}

// Login sends a client-decrypt server its access password. After it,
// OpenVault unlocks vaults locally and never sends a vault password.
func (c *Client) Login(ctx context.Context, accessPassword string) error {
	body, _ := json.Marshal(map[string]string{"password": accessPassword})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.endpoint("/api/login", nil), bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.hc.Do(req)
	if err != nil {
		return wrapTransport(err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, resp.Body)
	switch resp.StatusCode {
	case http.StatusOK:
		c.mu.Lock()
		c.accessPassword = accessPassword
		c.mu.Unlock()
		return nil
	case http.StatusUnauthorized:
		return ErrWrongAccessPassword
	case http.StatusNotFound, http.StatusMethodNotAllowed:
		return ErrNotClientDecrypt
	default:
		return fmt.Errorf("remote: login: HTTP %d", resp.StatusCode)
	}
}

// LoggedIn reports whether Login succeeded, so OpenVault will not send the
// vault password anywhere.
func (c *Client) LoggedIn() bool {
	_, ok := c.loggedIn()
	return ok
}

func (c *Client) loggedIn() (string, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.accessPassword, c.accessPassword != ""
}

// OpenVault opens a vault here over the server's ciphertext endpoints; the
// session decrypts and encrypts locally, and writes send the server only
// ciphertext (see write.go). It needs Login first and fails
// with ErrLoginRequired otherwise; the password is used only here.
func (c *Client) OpenVault(ctx context.Context, vaultID, password string) (*vault.Session, error) {
	if !c.LoggedIn() {
		return nil, ErrLoginRequired
	}
	s, err := vault.Open(&RawFS{c: c, vaultID: vaultID}, password)
	if errors.Is(err, vault.ErrWrongPassword) {
		return nil, ErrWrongPassword
	}
	if err != nil && errors.Is(err, vault.ErrNoConfig) {
		return nil, ErrNotFound
	}
	return s, err
}

// do sends a request, logging in again once if the server has expired the
// session (its idle timeout).
func (c *Client) do(build func() (*http.Request, error)) (*http.Response, error) {
	for attempt := 0; ; attempt++ {
		req, err := build()
		if err != nil {
			return nil, err
		}
		resp, err := c.hc.Do(req)
		if err != nil {
			return nil, wrapTransport(err)
		}
		if resp.StatusCode != http.StatusUnauthorized || attempt > 0 {
			return resp, nil
		}
		resp.Body.Close()
		access, ok := c.loggedIn()
		if !ok {
			return nil, ErrLocked
		}
		if err := c.Login(req.Context(), access); err != nil {
			return nil, fmt.Errorf("%w: login again failed: %v", ErrLocked, err)
		}
	}
}

func wrapTransport(err error) error {
	if errors.Is(err, ErrCertMismatch) {
		return ErrCertMismatch
	}
	return fmt.Errorf("remote: %w", err)
}

// RawFS is a vault.VFS over a server's ciphertext endpoints. Every path is a
// vault-relative ciphertext path.
type RawFS struct {
	c       *Client
	vaultID string
}

var _ vault.WriteVFS = (*RawFS)(nil)

func (r *RawFS) url(op, path string) string {
	return r.c.endpoint("/api/vaults/"+url.PathEscape(r.vaultID)+"/raw/"+op, url.Values{"path": {path}})
}

func (r *RawFS) get(method, op, path string, header http.Header) (*http.Response, error) {
	return r.getContext(context.Background(), method, op, path, header)
}

func (r *RawFS) getContext(ctx context.Context, method, op, path string, header http.Header) (*http.Response, error) {
	return r.c.do(func() (*http.Request, error) {
		req, err := http.NewRequestWithContext(ctx, method, r.url(op, path), nil)
		if err != nil {
			return nil, err
		}
		for k, v := range header {
			req.Header[k] = v
		}
		return req, nil
	})
}

// status turns an unexpected response into an error that vault understands:
// a missing path must be fs.ErrNotExist so it reports ErrNotFound.
func status(resp *http.Response, op, path string) error {
	switch resp.StatusCode {
	case http.StatusNotFound:
		return &fs.PathError{Op: op, Path: path, Err: fs.ErrNotExist}
	case http.StatusUnauthorized:
		return ErrLocked
	case http.StatusConflict:
		return &fs.PathError{Op: op, Path: path, Err: fs.ErrExist}
	case http.StatusForbidden:
		return &fs.PathError{Op: op, Path: path, Err: fs.ErrPermission}
	case http.StatusMethodNotAllowed:
		return &fs.PathError{Op: op, Path: path, Err: ErrServerCantWrite}
	case http.StatusRequestTimeout, http.StatusTooManyRequests:
		return fmt.Errorf("remote: %s %s: HTTP %d", op, path, resp.StatusCode)
	default:
		if resp.StatusCode >= 400 && resp.StatusCode < 500 {
			return fmt.Errorf("remote: %s %s: HTTP %d: %w", op, path, resp.StatusCode, xfer.ErrRefused)
		}
		return fmt.Errorf("remote: %s %s: HTTP %d", op, path, resp.StatusCode)
	}
}

// ReadAt fetches one byte range. A short result at the end of the file comes
// with io.EOF, as io.ReaderAt requires.
func (r *RawFS) ReadAt(path string, off int64, buf []byte) (int, error) {
	return r.ReadAtContext(context.Background(), path, off, buf)
}

// ReadAtContext is ReadAt, stopping when ctx is cancelled.
func (r *RawFS) ReadAtContext(ctx context.Context, path string, off int64, buf []byte) (int, error) {
	if len(buf) == 0 {
		return 0, nil
	}
	h := http.Header{"Range": {fmt.Sprintf("bytes=%d-%d", off, off+int64(len(buf))-1)}}
	resp, err := r.getContext(ctx, http.MethodGet, "file", path, h)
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

// FileSize asks for the ciphertext size with a HEAD request.
func (r *RawFS) FileSize(path string) (int64, error) {
	resp, err := r.get(http.MethodHead, "file", path, nil)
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

// ReadDir lists a ciphertext directory.
func (r *RawFS) ReadDir(path string) ([]vault.DirEntry, error) {
	resp, err := r.get(http.MethodGet, "list", path, nil)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, status(resp, "readdir", path)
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

// ReadFile fetches a whole (small) ciphertext file: gocryptfs.conf,
// gocryptfs.diriv, long-name sidecars.
func (r *RawFS) ReadFile(path string) ([]byte, error) {
	resp, err := r.get(http.MethodGet, "file", path, nil)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, status(resp, "read", path)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 64<<20))
}
