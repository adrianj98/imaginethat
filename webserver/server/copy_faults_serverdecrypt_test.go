package server

import (
	"context"
	"errors"
	"io"
	"log"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/adrianm/imagethat/core/faulttest"
	"github.com/adrianm/imagethat/core/remote"
	"github.com/adrianm/imagethat/core/transfer"
	"github.com/adrianm/imagethat/core/xfer"
)

// The copy fault table against a server-decrypt server, through the Go
// client's PlainVault with the fault proxy on the wire.

// decryptServer starts a server-decrypt server over root, which holds the
// fault vault at root/myvault. Again on the same root is a restart.
func decryptServer(t *testing.T, root string) *Server {
	t.Helper()
	srv, err := New(Config{Root: root, ScanDepth: 3, ThumbCacheBytes: 8 << 20, Logger: log.New(io.Discard, "", 0)})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	t.Cleanup(srv.Close)
	return srv
}

type decryptRig struct {
	root  string
	srv   *Server
	ts    *httptest.Server
	proxy *faulttest.Proxy
	v     *remote.PlainVault
	mu    sync.Mutex
}

func (d *decryptRig) vaultDir() string { return filepath.Join(d.root, "myvault") }

func (d *decryptRig) restart(t *testing.T) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.ts.CloseClientConnections()
	d.ts.Close()
	d.srv.Close()
	d.srv = decryptServer(t, d.root)
	d.ts = serve(t, d.srv)
	t.Cleanup(d.ts.Close)
	d.proxy.SetTarget(d.ts.Listener.Addr().String())
}

func newDecryptRig(t *testing.T, prepare func(dir string), timeout time.Duration) *decryptRig {
	t.Helper()
	d := &decryptRig{root: t.TempDir()}
	faultTemplate(t).Dir(t, d.vaultDir())
	if prepare != nil {
		prepare(d.vaultDir())
	}
	d.srv = decryptServer(t, d.root)
	d.ts = serve(t, d.srv)
	t.Cleanup(func() {
		d.mu.Lock()
		defer d.mu.Unlock()
		d.ts.Close()
	})
	d.proxy = faulttest.NewProxy(t, d.ts.Listener.Addr().String())
	if timeout == 0 {
		timeout = requestTimeout
	}
	rc, err := remote.New(d.proxy.URL(), remote.Options{Timeout: timeout})
	if err != nil {
		t.Fatal(err)
	}
	unlockMu.Lock()
	d.v, err = rc.UnlockVault(context.Background(), newClient(t, d.srv).vaultID(), faultTemplate(t).Password)
	unlockMu.Unlock()
	if err != nil {
		t.Fatalf("UnlockVault: %v", err)
	}
	return d
}

func decryptUpRig(t *testing.T, size int, timeout time.Duration) (*rig, *decryptRig) {
	want := payload(size)
	src := writeSource(t, want)
	d := newDecryptRig(t, func(dir string) {
		s, err := unlockLocal(t, dir)
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		if err := s.Mkdir(filepath.Dir(destPath)); err != nil {
			t.Fatal(err)
		}
	}, timeout)
	r := &rig{want: want, opts: faultOpts(), proxy: d.proxy, heal: d.proxy.Heal}
	r.copy = func(ctx context.Context) error {
		_, err := transfer.Copy(ctx, transfer.ServerDest(d.v), destPath, xfer.OpenFile(src), r.opts)
		return err
	}
	r.got, r.entries = localReaders(t, d.vaultDir())
	r.leftovers = func() []string { return tempsUnder(d.root) }
	return r, d
}

// decryptUp copies a file from this device into a server-decrypt vault.
var decryptUp = copyPath{name: "server-decrypt up", setup: func(t *testing.T, size int) *rig {
	r, _ := decryptUpRig(t, size, 0)
	return r
}}

// decryptDown copies a file out of a server-decrypt vault into a local one.
var decryptDown = copyPath{name: "server-decrypt down", setup: func(t *testing.T, size int) *rig {
	want := payload(size)
	src := writeSource(t, want)
	d := newDecryptRig(t, func(dir string) {
		s, err := unlockLocal(t, dir)
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		if err := s.Mkdir(filepath.Dir(destPath)); err != nil {
			t.Fatal(err)
		}
		if _, err := transfer.Copy(context.Background(), transfer.VaultDest(s), destPath, xfer.OpenFile(src), xfer.Options{}); err != nil {
			t.Fatal(err)
		}
	}, 0)
	dir := newLocalVault(t)
	local, err := unlockLocal(t, dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { local.Close() })
	if err := local.Mkdir(filepath.Dir(destPath)); err != nil {
		t.Fatal(err)
	}
	r := &rig{want: want, opts: faultOpts(), proxy: d.proxy, heal: d.proxy.Heal}
	r.copy = func(ctx context.Context) error {
		_, err := transfer.Copy(ctx, transfer.VaultDest(local), destPath, d.v.Opener(destPath), r.opts)
		return err
	}
	r.got, r.entries = localReaders(t, dir)
	r.leftovers = func() []string { return append(tempsUnder(dir), tempsUnder(d.root)...) }
	return r
}}

// decryptDeadline is the hang limit here. The server decrypts every request,
// and a verified copy reads the file three times (copy, source again, copy
// back); under the race detector with the whole table running, a healthy
// copy can pass the usual 10s.
const decryptDeadline = 30 * time.Second

func TestCopyFaultsServerDecrypt(t *testing.T) {
	for _, sc := range wireFaults(faultSize, faulttest.Down) {
		sc.deadline = decryptDeadline
		runScenario(t, decryptDown, faultSize, sc)
	}
	runScenario(t, decryptDown, faultSize, scenario{
		name:     "truncated response",
		arm:      armProxy(faulttest.Truncate(faultSize / 2)),
		want:     recovers,
		deadline: decryptDeadline,
	})
	for _, sc := range wireFaults(faultSize, faulttest.Up) {
		sc.deadline = decryptDeadline
		runScenario(t, decryptUp, faultSize, sc)
	}
}

func TestCopyFaultsServerDecryptRestart(t *testing.T) {
	var d *decryptRig
	restarting := copyPath{name: "server-decrypt up", setup: func(t *testing.T, size int) *rig {
		var r *rig
		r, d = decryptUpRig(t, size, 0)
		return r
	}}
	runScenario(t, restarting, faultSize, scenario{
		name: "server restarts mid-upload",
		arm: func(t *testing.T, r *rig) {
			r.opts.Attempts = 250
			r.proxy.Arm(faulttest.Fault{Dir: faulttest.Up, At: faultSize / 2, Action: faulttest.Outage})
			fired := r.proxy.FiredCh()
			go func() {
				<-fired
				d.restart(t)
				r.proxy.Heal()
			}()
		},
		want: recovers,
	})
}

func TestCopyFaultsServerDecryptCancelDuringStall(t *testing.T) {
	// A long timeout, so only the cancel can end the upload within a second.
	r, _ := decryptUpRig(t, faultSize, 30*time.Second)
	r.proxy.Arm(faulttest.Fault{Dir: faulttest.Up, At: faultSize / 2, Action: faulttest.Stall, For: time.Hour})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- r.copy(ctx) }()
	select {
	case <-r.proxy.FiredCh():
	case <-time.After(5 * time.Second):
		t.Fatal("the stall never started")
	}
	cancel()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Errorf("copy returned %v, want context.Canceled", err)
		}
	case <-time.After(time.Second):
		t.Fatal("the copy did not return within 1s of being cancelled")
	}
	r.proxy.Heal()
	r.assertNothing(t)
}
