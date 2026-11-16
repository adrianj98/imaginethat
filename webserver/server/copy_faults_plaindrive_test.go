package server

import (
	"context"
	"io"
	"net/http"
	"path/filepath"
	"strings"
	"testing"

	"github.com/adrianm/imagethat/core/drive"
	"github.com/adrianm/imagethat/core/drive/drivetest"
	"github.com/adrianm/imagethat/core/faulttest"
	"github.com/adrianm/imagethat/core/transfer"
	"github.com/adrianm/imagethat/core/xfer"
)

// The copy fault table against a plain (unencrypted) Google Drive folder.

type plainDrive struct {
	d      *drivetest.Server
	proxy  *faulttest.Proxy
	rootID string
	faulty *drive.Client // through the proxy
	clean  *drive.Client // past it
}

func newPlainDrive(t *testing.T) *plainDrive {
	t.Helper()
	pd := &plainDrive{d: drivetest.New()}
	t.Cleanup(pd.d.Close)
	pd.clean = drive.New(pd.d.Config())
	pd.proxy = faulttest.NewProxy(t, pd.d.Listener.Addr().String())
	pd.d.PublicURL = pd.proxy.URL()
	cfg := pd.d.Config()
	cfg.HTTPClient = &http.Client{Timeout: requestTimeout}
	pd.faulty = drive.New(cfg)
	pd.rootID = pd.d.AddFolder("root", "Photos")
	return pd
}

// read reads a file under the folder back, past the proxy.
func (pd *plainDrive) read(p string) ([]byte, error) {
	r := xfer.NewReader(context.Background(), transfer.DriveDest(pd.clean, pd.rootID).Open(p), xfer.Options{})
	defer r.Close()
	return io.ReadAll(r)
}

func (pd *plainDrive) leftovers() []string {
	var out []string
	var walk func(id, at string)
	walk = func(id, at string) {
		for _, name := range pd.d.Children(id) {
			if strings.HasPrefix(name, tempMark) {
				out = append(out, at+"/"+name)
				continue
			}
			walk(pd.d.Lookup(id, name), at+"/"+name)
		}
	}
	walk(pd.rootID, "")
	return out
}

// plainDriveUp copies a file from this device into a plain Drive folder.
var plainDriveUp = copyPath{name: "plain drive up", setup: func(t *testing.T, size int) *rig {
	want := payload(size)
	src := writeSource(t, want)
	pd := newPlainDrive(t)
	r := &rig{want: want, opts: faultOpts(), proxy: pd.proxy, heal: pd.proxy.Heal}
	r.copy = func(ctx context.Context) error {
		_, err := transfer.Copy(ctx, transfer.DriveDest(pd.faulty, pd.rootID), destPath, xfer.OpenFile(src), r.opts)
		return err
	}
	r.got = func() ([]byte, error) { return pd.read(destPath) }
	r.entries = func() ([]string, error) {
		return pd.d.Children(pd.d.Lookup(pd.rootID, filepath.Dir(destPath))), nil
	}
	r.leftovers = pd.leftovers
	return r
}}

// plainDriveDown copies a plain Drive file into a local vault.
var plainDriveDown = copyPath{name: "plain drive down", setup: func(t *testing.T, size int) *rig {
	want := payload(size)
	pd := newPlainDrive(t)
	id := pd.d.AddFile(pd.rootID, "src.bin", "application/octet-stream", want)

	dir := newLocalVault(t)
	local, err := unlockLocal(t, dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { local.Close() })
	if err := local.Mkdir(filepath.Dir(destPath)); err != nil {
		t.Fatal(err)
	}
	r := &rig{want: want, opts: faultOpts(), proxy: pd.proxy, heal: pd.proxy.Heal}
	r.copy = func(ctx context.Context) error {
		_, err := transfer.Copy(ctx, transfer.VaultDest(local), destPath, transfer.DriveOpener(pd.faulty, id), r.opts)
		return err
	}
	r.got, r.entries = localReaders(t, dir)
	r.leftovers = func() []string { return append(tempsUnder(dir), pd.leftovers()...) }
	return r
}}

func TestCopyFaultsPlainDrive(t *testing.T) {
	for _, sc := range wireFaults(faultSize, faulttest.Down) {
		runScenario(t, plainDriveDown, faultSize, sc)
	}
	for _, size := range []int{faultSize, driveBigSize} {
		for _, sc := range wireFaults(size, faulttest.Up) {
			sc.deadline = driveDeadline
			if size == driveBigSize {
				sc.name = "resumable, " + sc.name
			}
			runScenario(t, plainDriveUp, size, sc)
		}
	}
}
