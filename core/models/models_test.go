package models

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"math/rand"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// host serves files with Range support and can misbehave.
type host struct {
	files map[string][]byte
	// cutAfter, when > 0, ends each response after that many bytes.
	cutAfter atomic.Int64
	// status, when set, is answered to every request.
	status atomic.Int64
	// noRange makes the host ignore Range and send whole files.
	noRange  atomic.Bool
	requests atomic.Int64
	ranges   atomic.Int64
	agent    atomic.Value
}

func (h *host) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	h.requests.Add(1)
	h.agent.Store(r.Header.Get("User-Agent"))
	if s := h.status.Load(); s != 0 {
		w.WriteHeader(int(s))
		return
	}
	data, ok := h.files[strings.TrimPrefix(r.URL.Path, "/")]
	if !ok {
		http.NotFound(w, r)
		return
	}
	if r.Header.Get("Range") != "" {
		h.ranges.Add(1)
		if h.noRange.Load() {
			r.Header.Del("Range")
		}
	}
	if cut := h.cutAfter.Load(); cut > 0 {
		w = &cutWriter{ResponseWriter: w, left: cut}
	}
	http.ServeContent(w, r, "", time.Time{}, bytes.NewReader(data))
}

// cutWriter drops the connection after `left` body bytes.
type cutWriter struct {
	http.ResponseWriter
	left int64
}

func (c *cutWriter) Write(p []byte) (int, error) {
	if int64(len(p)) > c.left {
		c.ResponseWriter.Write(p[:c.left])
		if f, ok := c.ResponseWriter.(http.Flusher); ok {
			f.Flush()
		}
		panic(http.ErrAbortHandler)
	}
	c.left -= int64(len(p))
	return c.ResponseWriter.Write(p)
}

func sum(b []byte) string {
	s := sha256.Sum256(b)
	return hex.EncodeToString(s[:])
}

// fixture is a store with one two-file model served by a test host.
func fixture(t *testing.T) (*Store, *host, Model) {
	t.Helper()
	rng := rand.New(rand.NewSource(1))
	a, b := make([]byte, 3<<20), make([]byte, 1<<20)
	rng.Read(a)
	rng.Read(b)
	h := &host{files: map[string][]byte{"a.bin": a, "b.bin": b}}
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	m := Model{ID: "test", Version: "1", Files: []File{
		{Name: "a.bin", Role: "diffusion", URL: srv.URL + "/a.bin", Size: int64(len(a)), SHA256: sum(a)},
		{Name: "b.bin", Role: "vae", URL: srv.URL + "/b.bin", Size: int64(len(b)), SHA256: sum(b)},
	}}
	return &Store{Dir: t.TempDir(), Models: []Model{m}, RetryWait: time.Millisecond, Stall: 2 * time.Second}, h, m
}

func TestCatalogIsValid(t *testing.T) {
	models := Catalog()
	if len(models) == 0 {
		t.Fatal("no models in the manifest")
	}
	for _, m := range models {
		if m.ID == "" || m.Version == "" || m.License == "" || m.LicenseURL == "" || m.Source == "" || m.Does == "" {
			t.Errorf("%s: a field the consent sheet shows is empty", m.ID)
		}
		for _, f := range m.Files {
			if len(f.SHA256) != 64 || f.Size <= 0 || f.Role == "" {
				t.Errorf("%s/%s: bad size, role or checksum", m.ID, f.Name)
			}
			// A pinned URL names a commit, so the bytes can't change under the checksum.
			if !strings.HasPrefix(f.URL, "https://") || strings.Contains(f.URL, "/resolve/main/") {
				t.Errorf("%s/%s: URL must be https and pinned to a commit", m.ID, f.Name)
			}
			// Data only: never something that can run.
			switch filepath.Ext(f.Name) {
			case ".gguf", ".safetensors", ".onnx":
			default:
				t.Errorf("%s/%s: not a data format", m.ID, f.Name)
			}
		}
	}
}

func TestDownloadInstalls(t *testing.T) {
	s, h, m := fixture(t)
	if st := s.Status()[0]; st.Installed || st.OnDisk != 0 {
		t.Fatalf("fresh store: %+v", st)
	}
	if _, err := s.Path("test", "vae"); !errors.Is(err, ErrNotInstalled) {
		t.Fatalf("Path before download: %v", err)
	}
	var last, total int64
	checked := 0
	err := s.Download(context.Background(), "test", Progress{
		Bytes: func(d, tot int64) { last, total = d, tot },
		Checking: func(on bool) {
			if on {
				checked++
			}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if last != m.Size() || total != m.Size() {
		t.Errorf("progress ended at %d of %d, want %d", last, total, m.Size())
	}
	if checked != 2 {
		t.Errorf("checked %d files, want 2", checked)
	}
	st := s.Status()[0]
	if !st.Installed || st.OnDisk < m.Size() {
		t.Errorf("after download: %+v", st)
	}
	p, err := s.Path("test", "vae")
	if err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(p)
	if !bytes.Equal(got, h.files["b.bin"]) {
		t.Error("the installed file differs from the host's")
	}
	if left, _ := filepath.Glob(filepath.Join(s.Dir, "test", "1", "*"+partSuffix)); len(left) != 0 {
		t.Errorf("part files left behind: %v", left)
	}
	if h.agent.Load() != userAgent {
		t.Errorf("User-Agent %q", h.agent.Load())
	}
	// A second call fetches nothing.
	before := h.requests.Load()
	if err := s.Download(context.Background(), "test", Progress{}); err != nil {
		t.Fatal(err)
	}
	if h.requests.Load() != before {
		t.Error("an installed model was requested again")
	}
}

func TestDroppedConnectionsResume(t *testing.T) {
	s, h, _ := fixture(t)
	h.cutAfter.Store(700 << 10) // every response dies after 700 KB
	if err := s.Download(context.Background(), "test", Progress{}); err != nil {
		t.Fatal(err)
	}
	if !s.Status()[0].Installed {
		t.Fatal("not installed")
	}
	if h.ranges.Load() < 4 {
		t.Errorf("only %d ranged requests; the download didn't resume", h.ranges.Load())
	}
}

func TestCancelKeepsPartAndNextCallResumes(t *testing.T) {
	s, h, m := fixture(t)
	ctx, cancel := context.WithCancel(context.Background())
	h.cutAfter.Store(1 << 20)
	err := s.Download(ctx, "test", Progress{Bytes: func(d, _ int64) {
		if d >= 1<<20 {
			cancel()
		}
	}})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled download: %v", err)
	}
	part := filepath.Join(s.Dir, "test", "1", "a.bin"+partSuffix)
	st, err := os.Stat(part)
	if err != nil || st.Size() < 1<<20 {
		t.Fatalf("part file after cancel: %v %v", st, err)
	}
	if s.Status()[0].Installed {
		t.Fatal("installed after a cancel")
	}
	h.cutAfter.Store(0)
	h.ranges.Store(0)
	var first int64 = -1
	if err := s.Download(context.Background(), "test", Progress{Bytes: func(d, _ int64) {
		if first < 0 {
			first = d
		}
	}}); err != nil {
		t.Fatal(err)
	}
	if first < 1<<20 {
		t.Errorf("the second attempt started at %d bytes, not where the first stopped", first)
	}
	if h.ranges.Load() == 0 {
		t.Error("the second attempt didn't ask for a range")
	}
	if !s.Status()[0].Installed || s.Status()[0].Bytes != m.Size() {
		t.Error("not installed after resuming")
	}
}

func TestHostWithoutRangeStartsOver(t *testing.T) {
	s, h, _ := fixture(t)
	dir := filepath.Join(s.Dir, "test", "1")
	os.MkdirAll(dir, 0o755)
	// A part file whose bytes are wrong: only a restart gives a good file.
	os.WriteFile(filepath.Join(dir, "a.bin"+partSuffix), bytes.Repeat([]byte{7}, 1<<20), 0o644)
	h.noRange.Store(true)
	if err := s.Download(context.Background(), "test", Progress{}); err != nil {
		t.Fatal(err)
	}
	if !s.Status()[0].Installed {
		t.Fatal("not installed")
	}
}

func TestWrongBytesAreRejectedAndDeleted(t *testing.T) {
	s, h, _ := fixture(t)
	h.files["b.bin"][5] ^= 0xff
	err := s.Download(context.Background(), "test", Progress{})
	if !errors.Is(err, ErrChecksum) {
		t.Fatalf("got %v, want ErrChecksum", err)
	}
	dir := filepath.Join(s.Dir, "test", "1")
	for _, name := range []string{"b.bin", "b.bin" + partSuffix, readyMarker} {
		if _, err := os.Stat(filepath.Join(dir, name)); err == nil {
			t.Errorf("%s exists after a checksum failure", name)
		}
	}
	if s.Status()[0].Installed {
		t.Error("installed with a bad file")
	}
	if _, err := s.Path("test", "diffusion"); !errors.Is(err, ErrNotInstalled) {
		t.Errorf("Path with a file missing: %v", err)
	}
}

func TestMissingFileIsGone(t *testing.T) {
	s, h, _ := fixture(t)
	delete(h.files, "a.bin")
	if err := s.Download(context.Background(), "test", Progress{}); !errors.Is(err, ErrGone) {
		t.Fatalf("got %v, want ErrGone", err)
	}
}

func TestServerErrorsAreRetriedThenReported(t *testing.T) {
	s, h, _ := fixture(t)
	h.status.Store(http.StatusServiceUnavailable)
	go func() {
		for h.requests.Load() < 3 {
			time.Sleep(time.Millisecond)
		}
		h.status.Store(0)
	}()
	if err := s.Download(context.Background(), "test", Progress{}); err != nil {
		t.Fatalf("a host that recovered: %v", err)
	}

	s2, h2, _ := fixture(t)
	h2.status.Store(http.StatusTooManyRequests)
	err := s2.Download(context.Background(), "test", Progress{})
	if err == nil || errors.Is(err, ErrGone) || errors.Is(err, ErrChecksum) {
		t.Fatalf("a host that never recovers: %v", err)
	}
	if h2.requests.Load() < 8 {
		t.Errorf("gave up after %d requests", h2.requests.Load())
	}
}

func TestRemove(t *testing.T) {
	s, _, _ := fixture(t)
	if err := s.Download(context.Background(), "test", Progress{}); err != nil {
		t.Fatal(err)
	}
	if err := s.Remove("test"); err != nil {
		t.Fatal(err)
	}
	if st := s.Status()[0]; st.Installed || st.OnDisk != 0 {
		t.Errorf("after remove: %+v", st)
	}
	if _, err := os.Stat(filepath.Join(s.Dir, "test")); err == nil {
		t.Error("the model's folder is still there")
	}
	if err := s.Remove("nope"); !errors.Is(err, ErrUnknownModel) {
		t.Errorf("removing an unknown model: %v", err)
	}
}

func TestNewVersionReplacesOld(t *testing.T) {
	s, _, m := fixture(t)
	if err := s.Download(context.Background(), "test", Progress{}); err != nil {
		t.Fatal(err)
	}
	m.Version = "2"
	s.Models = []Model{m}
	if s.Status()[0].Installed {
		t.Fatal("version 2 reads as installed before it was downloaded")
	}
	if err := s.Download(context.Background(), "test", Progress{}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(s.Dir, "test", "1")); err == nil {
		t.Error("version 1 was kept after version 2 was installed")
	}
	if !s.Status()[0].Installed {
		t.Error("version 2 not installed")
	}
}

func TestUnknownModel(t *testing.T) {
	s, _, _ := fixture(t)
	if err := s.Download(context.Background(), "nope", Progress{}); !errors.Is(err, ErrUnknownModel) {
		t.Fatalf("got %v", err)
	}
}
