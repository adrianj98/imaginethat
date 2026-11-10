//go:build shimtest

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	gdrive "github.com/adrianm/imagethat/core/drive"
	"github.com/adrianm/imagethat/core/drive/drivetest"
	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/source/drive"
	"github.com/adrianm/imagethat/core/source/folder"
	"github.com/adrianm/imagethat/core/source/server"
	"github.com/adrianm/imagethat/core/xfer"
)

// jok decodes a {"ok":...} result into v, failing on anything else.
func jok(t *testing.T, result string, v any) {
	t.Helper()
	var r struct {
		OK    json.RawMessage `json:"ok"`
		Error string          `json:"error"`
	}
	if err := json.Unmarshal([]byte(result), &r); err != nil {
		t.Fatalf("bad JSON %q: %v", result, err)
	}
	if r.Error != "" || r.OK == nil {
		t.Fatalf("not ok: %s", result)
	}
	if v != nil {
		if err := json.Unmarshal(r.OK, v); err != nil {
			t.Fatalf("decode %q: %v", r.OK, err)
		}
	}
}

func wantErr(t *testing.T, result, prefix string) {
	t.Helper()
	var r struct {
		Error string `json:"error"`
	}
	if err := json.Unmarshal([]byte(result), &r); err != nil {
		t.Fatalf("bad JSON %q: %v", result, err)
	}
	if !strings.HasPrefix(r.Error, prefix) || r.Error == "" {
		t.Fatalf("got %q, want an error starting %q", result, prefix)
	}
}

func startManager(t *testing.T) {
	t.Helper()
	tResetSource()
	t.Cleanup(tResetSource)
	if rc := tSourceInit(t.TempDir()); rc != 0 {
		t.Fatalf("SourceManagerInit = %d", rc)
	}
}

func addFolder(t *testing.T, dir string) string {
	t.Helper()
	raw, _ := json.Marshal(map[string]string{"path": dir})
	var id string
	jok(t, tSourceAdd("folder", string(raw)), &id)
	return id
}

func waitUntil(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func TestSourceExportsBeforeInit(t *testing.T) {
	tResetSource()
	for _, r := range tSourceEveryExportBeforeInit() {
		if !strings.Contains(r, "not initialised") {
			t.Errorf("got %q, want the not-initialised error", r)
		}
	}
	if n, _ := tSourceOpen("x", "y"); n != -1 {
		t.Errorf("SourceOpen before init = %d, want -1", n)
	}
	if tSourceFileSize(7) != -1 {
		t.Error("SourceFileSize on no handle should be -1")
	}
	if _, n, msg := tSourceReadAt(7, 0, 1); n != -1 || msg == "" {
		t.Errorf("SourceReadAt on no handle = %d, %q", n, msg)
	}
	if n, msg := tSourceWrite(7, []byte{1}); n != -1 || msg == "" {
		t.Errorf("SourceWrite on no handle = %d, %q", n, msg)
	}
	wantErr(t, tSourceCommit(7), "source: no writer")
}

func TestSourceManagerInitChecks(t *testing.T) {
	tResetSource()
	t.Cleanup(tResetSource)
	if rc := tSourceInit(""); rc != -1 {
		t.Errorf("empty dir: %d, want -1", rc)
	}
	if rc := tSourceInitNoEmit(t.TempDir()); rc != -1 {
		t.Errorf("missing callback: %d, want -1", rc)
	}
	if rc := tSourceInit(t.TempDir()); rc != 0 {
		t.Fatalf("init: %d", rc)
	}
	if rc := tSourceInit(t.TempDir()); rc != -4 {
		t.Errorf("second init: %d, want -4", rc)
	}
}

func TestSourceConfigureCacheSetsEveryType(t *testing.T) {
	t.Cleanup(func() { tSourceConfigureCache("", 0) })
	jok(t, tSourceConfigureCache(t.TempDir(), 1<<20), nil)
	if folder.Default.Ranges == nil || drive.Default.Ranges == nil || server.Default.Ranges == nil {
		t.Fatalf("Ranges not set: %v %v %v", folder.Default.Ranges, drive.Default.Ranges, server.Default.Ranges)
	}
	if folder.Default.Ranges != drive.Default.Ranges || drive.Default.Ranges != server.Default.Ranges {
		t.Error("the three types should share one store")
	}
	jok(t, tSourceConfigureCache("", 0), nil)
	if folder.Default.Ranges != nil {
		t.Error("an empty dir should turn the cache off")
	}
}

func TestSourceConfigureCacheReportsAFailure(t *testing.T) {
	notADir := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(notADir, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	wantErr(t, tSourceConfigureCache(filepath.Join(notADir, "cache"), 0), "")
}

func TestSourceFolderRoundTrip(t *testing.T) {
	startManager(t)
	dir := t.TempDir()
	want := pattern(3, 5000)
	if err := os.WriteFile(filepath.Join(dir, "a.bin"), want, 0o600); err != nil {
		t.Fatal(err)
	}
	id := addFolder(t, dir)

	var entries []source.Entry
	jok(t, tSourceList(id, ""), &entries)
	if len(entries) != 1 || entries[0].Name != "a.bin" || entries[0].Size != 5000 {
		t.Fatalf("entries = %+v", entries)
	}
	if err := os.Mkdir(filepath.Join(dir, "empty"), 0o700); err != nil {
		t.Fatal(err)
	}
	var empty []source.Entry
	if r := tSourceList(id, "empty"); !strings.Contains(r, `"ok":[]`) {
		t.Errorf("an empty listing should be []: %s", r)
	} else {
		jok(t, r, &empty)
	}
	wantErr(t, tSourceList(id, "gone"), "not_found:")

	f, msg := tSourceOpen(id, "a.bin")
	if f <= 0 || msg != "" {
		t.Fatalf("open = %d, %q", f, msg)
	}
	if tSourceFileSize(f) != 5000 {
		t.Errorf("size = %d", tSourceFileSize(f))
	}
	got, n, msg := tSourceReadAt(f, 4000, 4096)
	if n != 1000 || msg != "" || !bytes.Equal(got, want[4000:]) {
		t.Errorf("read at end: %d bytes, %q", n, msg)
	}
	if _, n, msg := tSourceReadAt(f, 5000, 16); n != 0 || msg != "" {
		t.Errorf("read past end: %d, %q", n, msg)
	}
	tSourceCloseFile(f)
	if tSourceFileSize(f) != -1 {
		t.Error("closed handle still valid")
	}

	w, msg := tSourceCreate(id, "sub/new.bin")
	if w <= 0 || msg != "" {
		t.Fatalf("create = %d, %q", w, msg)
	}
	if n, msg := tSourceWrite(w, want[:1234]); n != 1234 || msg != "" {
		t.Fatalf("write = %d, %q", n, msg)
	}
	tSourceAbort(w)
	if _, err := os.Stat(filepath.Join(dir, "sub", "new.bin")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("abort left a file: %v", err)
	}
	wantErr(t, tSourceCommit(w), "source: no writer")

	w, _ = tSourceCreate(id, "sub/new.bin")
	tSourceWrite(w, want[:1234])
	jok(t, tSourceCommit(w), nil)
	onDisk, err := os.ReadFile(filepath.Join(dir, "sub", "new.bin"))
	if err != nil || !bytes.Equal(onDisk, want[:1234]) {
		t.Errorf("committed file: %d bytes, %v", len(onDisk), err)
	}

	jok(t, tSourceMkdir(id, "made"), nil)
	jok(t, tSourceDelete(id, "made"), nil)
	if _, err := os.Stat(filepath.Join(dir, "made")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("deleted folder remains: %v", err)
	}

	waitUntil(t, "a sidebar event", func() bool {
		tHost.Lock()
		defer tHost.Unlock()
		for _, raw := range tHost.events {
			var e source.Event
			if json.Unmarshal([]byte(raw), &e) == nil && e.Kind == "sidebar" && e.SourceID == id {
				return true
			}
		}
		return false
	})
	if rows := tSourceRows(); !strings.Contains(rows, `"SourceID":"`+id+`"`) {
		t.Errorf("rows = %s", rows)
	}
}

func TestSourceWithoutCacherIsUnsupported(t *testing.T) {
	startManager(t)
	id := addFolder(t, t.TempDir())
	wantErr(t, tSourceCacheStart(id, "a"), "unsupported:")
	wantErr(t, tSourceIsCached(id, "a"), "unsupported:")
	wantErr(t, tSourceCachedRanges(id, "a"), "unsupported:")
	wantErr(t, tSourceUncache(id, "a"), "unsupported:")
	wantErr(t, tSourcePrefetch(id, "a", 1, 1), "unsupported:")
	var can bool
	jok(t, tSourceCanCache(id), &can)
	if can {
		t.Error("a folder should not be able to cache")
	}
}

func TestSourceVaultOnLocalFolderCannotCache(t *testing.T) {
	startManager(t)
	vaultDir := copyFixture(t)
	id := addFolder(t, filepath.Dir(vaultDir))
	var vid string
	jok(t, tSourceUnlock(id, filepath.Base(vaultDir), fixturePassword, false), &vid)
	var can bool
	jok(t, tSourceCanCache(vid), &can)
	if can {
		t.Error("a vault on a local folder should not be able to cache")
	}
}

// fakeCacheReached says a "cacher" fake job has read its first bytes.
var fakeCacheReached = make(chan struct{}, 8)

func TestSourceCacheJob(t *testing.T) {
	startManager(t)
	var id string
	jok(t, tSourceAdd("shimfake", `{"mode":"cacher"}`), &id)
	var can bool
	jok(t, tSourceCanCache(id), &can)
	if !can {
		t.Error("the fake can cache")
	}
	var cached bool
	jok(t, tSourceIsCached(id, "a"), &cached)
	if !cached {
		t.Error("the fake reports every file cached")
	}

	var job string
	jok(t, tSourceCacheStart(id, "a"), &job)
	<-fakeCacheReached
	rc, done, total, _ := tSourceCacheProgress(job)
	if rc != 0 || done != fakeCachePrefix || total != fakeCacheSize {
		t.Errorf("progress = %d, %d of %d", rc, done, total)
	}
	tSourceCacheCancel(job)
	waitForCacheEvent(t, job, "cancelled:")
	if rc, _, _, _ := tSourceCacheProgress(job); rc != -1 {
		t.Errorf("a finished job reports %d, want -1", rc)
	}

	jok(t, tSourceCacheStart(id, "a"), &job)
	<-fakeCacheReached
	jok(t, tSourceRemove(id), nil)
	waitForCacheEvent(t, job, "cancelled:")
	if rc, _, _, _ := tSourceCacheProgress(job); rc != -1 {
		t.Errorf("a job on a removed source reports %d, want -1", rc)
	}
}

func waitForCacheEvent(t *testing.T, job, messagePrefix string) {
	t.Helper()
	waitUntil(t, "the cache event", func() bool {
		tHost.Lock()
		defer tHost.Unlock()
		for _, raw := range tHost.events {
			var e source.Event
			if json.Unmarshal([]byte(raw), &e) == nil && e.Kind == "cache" && e.Job == job &&
				strings.HasPrefix(e.Message, messagePrefix) {
				return true
			}
		}
		return false
	})
}

// A real connect failure reaches Swift with its code.
func TestSourceReportsTheConnectError(t *testing.T) {
	tResetSource()
	t.Cleanup(tResetSource)
	dir := t.TempDir()
	if rc := tSourceInit(dir); rc != 0 {
		t.Fatalf("init = %d", rc)
	}
	var id string
	jok(t, tSourceAdd("shimfake", `{"mode":"writable"}`), &id)

	tRestartManager(t, dir) // the next use has to connect
	fakeConnectErr.Store(&gdrive.ErrAuth)
	defer fakeConnectErr.Store(nil)

	wantErr(t, tSourceMkdir(id, "m"), "auth:")
	if n, msg := tSourceOpen(id, "f"); n != -1 || !strings.HasPrefix(msg, "auth:") {
		t.Errorf("open = %d, %q", n, msg)
	}
}

func tRestartManager(t *testing.T, dir string) {
	t.Helper()
	tDropManager()
	if rc := tSourceInit(dir); rc != 0 {
		t.Fatalf("init = %d", rc)
	}
}

func TestSourceVaultUnlockAndSavedPassword(t *testing.T) {
	startManager(t)
	vaultDir := copyFixture(t)
	id := addFolder(t, filepath.Dir(vaultDir))
	root := filepath.Base(vaultDir)

	wantErr(t, tSourceUnlock(id, root, "nope", false), "wrong_password:")
	wantErr(t, tSourceUnlock(id, root, "", false), "wrong_password:")

	var vid string
	jok(t, tSourceUnlock(id, root, fixturePassword, true), &vid)
	if !strings.HasPrefix(vid, "vault-") {
		t.Fatalf("vault ID %q", vid)
	}
	tHost.Lock()
	saved := len(tHost.secrets)
	tHost.Unlock()
	if saved != 1 {
		t.Fatalf("saved %d secrets, want 1", saved)
	}
	var again string
	jok(t, tSourceUnlock(id, root, "", false), &again)
	if again != vid {
		t.Errorf("an open vault should keep its ID: %q, %q", again, vid)
	}
}

func TestSourceDecodersReadThroughTheBridge(t *testing.T) {
	startManager(t)
	dir := t.TempDir()
	video := pattern(9, 9000)
	image := pattern(10, 300)
	if err := os.WriteFile(filepath.Join(dir, "clip.mp4"), video, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "shot.heic"), image, 0o600); err != nil {
		t.Fatal(err)
	}
	jpeg := []byte{0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3}
	tHost.Lock()
	tHost.videoResult, tHost.afterImage = jpeg, jpeg
	tHost.Unlock()
	id := addFolder(t, dir)

	got, msg := tSourceThumbnail(id, "clip.mp4", 64)
	if msg != "" || !bytes.Equal(got, jpeg) {
		t.Fatalf("video thumbnail: %v, %q", got, msg)
	}
	tHost.Lock()
	vd, vs, vf := tHost.videoData, tHost.videoSize, tHost.videoFile
	tHost.Unlock()
	if vs != 9000 || !bytes.Equal(vd, video) {
		t.Fatalf("video callback read %d of %d bytes", len(vd), vs)
	}
	if tSourceFileSize(vf) != -1 {
		t.Error("the video handle should end with the callback")
	}

	got, msg = tSourceThumbnail(id, "shot.heic", 64)
	if msg != "" || !bytes.Equal(got, jpeg) {
		t.Fatalf("image thumbnail: %v, %q", got, msg)
	}
	tHost.Lock()
	imageData, ext := tHost.imageData, tHost.imageExt
	tHost.Unlock()
	if !bytes.Equal(imageData, image) || !strings.Contains(ext, "heic") {
		t.Fatalf("image callback got %d bytes, ext %q", len(imageData), ext)
	}

	tHost.Lock()
	tHost.videoResult = nil
	tHost.Unlock()
	if err := os.WriteFile(filepath.Join(dir, "other.mp4"), video, 0o600); err != nil {
		t.Fatal(err)
	}
	if got, msg := tSourceThumbnail(id, "other.mp4", 64); got != nil || msg != "" {
		t.Errorf("no preview should be an empty result: %v, %q", got, msg)
	}
}

func TestSourceCopyBatch(t *testing.T) {
	startManager(t)
	from, to := t.TempDir(), t.TempDir()
	want := pattern(5, 2048)
	if err := os.WriteFile(filepath.Join(from, "c.bin"), want, 0o600); err != nil {
		t.Fatal(err)
	}
	a, b := addFolder(t, from), addFolder(t, to)
	raw, _ := json.Marshal([]source.CopyItem{{FromSource: a, FromPath: "c.bin", ToSource: b, ToPath: "c.bin"}})
	var job string
	jok(t, tSourceCopyStart(string(raw)), &job)
	waitUntil(t, "the batch to finish", func() bool {
		var st []source.BatchStatus
		jok(t, tSourceBatches(), &st)
		return len(st) == 1 && st[0].ID == job && st[0].Finished
	})
	got, err := os.ReadFile(filepath.Join(to, "c.bin"))
	if err != nil || !bytes.Equal(got, want) {
		t.Fatalf("copied file: %d bytes, %v", len(got), err)
	}
	wantErr(t, tSourceCopyStart("not json"), "")

	tSourceClearFinished()
	var left []source.BatchStatus
	jok(t, tSourceBatches(), &left)
	if len(left) != 0 {
		t.Errorf("SourceClearFinished left %d batches", len(left))
	}
}

func TestSourceLastAndRemove(t *testing.T) {
	startManager(t)
	id := addFolder(t, t.TempDir())
	var last struct{ ID, Path string }
	jok(t, tSourceLast(), &last)
	if last.ID != "" || last.Path != "" {
		t.Errorf("no last location expected, got %+v", last)
	}
	tSourceRestore()
	jok(t, tSourceSetLast(id, "here"), nil)
	jok(t, tSourceLast(), &last)
	if last.ID != id || last.Path != "here" {
		t.Errorf("last = %+v", last)
	}
	jok(t, tSourceRemove(id), nil)
	if r := tSourceRows(); !strings.Contains(r, `"ok":[]`) {
		t.Errorf("rows after remove: %s", r)
	}
	if r := tSourceDelete("nope", "x"); !strings.Contains(r, "no source nope") {
		t.Errorf("unknown source: %s", r)
	}
}

// gatedPuts holds every chunk upload until it is released or its request is
// cancelled, so a Write can be caught while it is on the network.
type gatedPuts struct {
	reached, release chan struct{}
	once             sync.Once
}

func (g *gatedPuts) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.Method == http.MethodPut {
		g.once.Do(func() { close(g.reached) })
		select {
		case <-g.release:
		case <-r.Context().Done():
			return nil, r.Context().Err()
		}
	}
	return http.DefaultTransport.RoundTrip(r)
}

// Aborting while a Write is sending a chunk must stop the Write promptly, with
// no race on the upload's buffer.
func TestSourceAbortDuringDriveWrite(t *testing.T) {
	startManager(t)
	srv := drivetest.New()
	defer srv.Close()
	gate := &gatedPuts{reached: make(chan struct{}), release: make(chan struct{})}
	defer close(gate.release)
	drive.Default.Endpoints = func(c *gdrive.Config) {
		fake := srv.Config()
		c.APIBase, c.TokenURL, c.AuthURL = fake.APIBase, fake.TokenURL, fake.AuthURL
		c.HTTPClient = &http.Client{Transport: gate}
	}
	defer func() { drive.Default.Endpoints = nil }()
	tHost.Lock()
	tHost.secrets[drive.RefreshTokenKey] = srv.Config().RefreshToken
	tHost.Unlock()

	var id string
	jok(t, tSourceAdd("googleDrive", `{"clientID":"client","clientSecret":"secret"}`), &id)
	w, msg := tSourceCreate(id, "big.bin")
	if w <= 0 {
		t.Fatalf("create = %d, %q", w, msg)
	}
	chunk := pattern(1, 8<<20) // one full upload chunk, so the Write goes to the network
	wrote := make(chan int64, 1)
	go func() {
		n, _ := tSourceWrite(w, chunk)
		wrote <- n
	}()
	select {
	case <-gate.reached:
	case <-time.After(10 * time.Second):
		t.Fatal("the chunk never started")
	}
	aborted := make(chan struct{})
	go func() {
		tSourceAbort(w)
		close(aborted)
	}()
	select {
	case n := <-wrote:
		if n != -1 {
			t.Errorf("interrupted write = %d, want -1", n)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the Write did not stop after SourceAbort")
	}
	select {
	case <-aborted:
	case <-time.After(5 * time.Second):
		t.Fatal("SourceAbort did not return")
	}
	if got := srv.Lookup("root", "big.bin"); got != "" {
		t.Errorf("an aborted upload left %s", got)
	}
}

// fakeType is a source type with a writer that cannot abort, and one that
// cannot write at all and offers a button.
type fakeType struct{}

var (
	fakeCloses, fakeActionRuns atomic.Int32
	fakeConnectErr             atomic.Pointer[error]
)

const (
	fakeCacheSize   = 4096
	fakeCachePrefix = 1024
)

func init() { source.Register(fakeType{}) }

func (fakeType) Info() source.TypeInfo {
	return source.TypeInfo{ID: "shimfake", Name: "Fake", Section: source.SectionFolders, Order: 99}
}

func (fakeType) Fields() []source.Field {
	return []source.Field{{ID: "mode", Label: "Mode", Kind: source.FieldText}}
}

func (fakeType) Connect(_ context.Context, cfg source.Config, _ source.Host) (source.Source, error) {
	if e := fakeConnectErr.Load(); e != nil {
		return nil, *e
	}
	switch cfg.Values["mode"] {
	case "readonly":
		return fakeReadOnly{}, nil
	case "cacher":
		return fakeCacher{}, nil
	}
	return fakeWritable{}, nil
}

// fakeCacher reads the start of a file, says so, and waits to be cancelled.
type fakeCacher struct{ fakeReadOnly }

func (fakeCacher) Cache(ctx context.Context, _ string, opts xfer.Options) error {
	r := xfer.NewReader(ctx, func() (xfer.Source, error) { return fakeCacheFile{}, nil }, opts)
	defer r.Close()
	if _, err := io.ReadFull(r, make([]byte, fakeCachePrefix)); err != nil {
		return err
	}
	fakeCacheReached <- struct{}{}
	<-ctx.Done()
	return ctx.Err()
}
func (fakeCacher) IsCached(string) bool                                 { return true }
func (fakeCacher) Uncache(string) error                                 { return nil }
func (fakeCacher) CachedFractions(string) [][2]float64                  { return nil }
func (fakeCacher) Prefetch(context.Context, string, int64, int64) error { return nil }

type fakeCacheFile struct{}

func (fakeCacheFile) ReadAt(p []byte, off int64) (int, error) {
	n := len(p)
	if int64(n) > fakeCacheSize-off {
		n = int(fakeCacheSize - off)
	}
	if n <= 0 {
		return 0, io.EOF
	}
	return n, nil
}
func (fakeCacheFile) Close() error { return nil }
func (fakeCacheFile) Size() int64  { return fakeCacheSize }

type fakeReadOnly struct{}

func (fakeReadOnly) List(context.Context, string) ([]source.Entry, error) { return nil, nil }
func (fakeReadOnly) Open(context.Context, string) (xfer.Source, error) {
	return nil, errors.New("no files")
}
func (fakeReadOnly) Close() error { return nil }

func (fakeReadOnly) Actions(context.Context) ([]source.Action, error) {
	return []source.Action{{ID: "go", Label: "Go", Enabled: true}}, nil
}
func (fakeReadOnly) Run(_ context.Context, id string, args map[string]string) error {
	if id == "go" && args["k"] == "v" {
		fakeActionRuns.Add(1)
	}
	return nil
}

type fakeWritable struct{ fakeReadOnly }

func (fakeWritable) Create(context.Context, string) (io.WriteCloser, error) {
	return fakeWriter{}, nil
}
func (fakeWritable) Mkdir(context.Context, string) error          { return nil }
func (fakeWritable) Delete(context.Context, string) error         { return nil }
func (fakeWritable) Rename(context.Context, string, string) error { return nil }

type fakeWriter struct{}

func (fakeWriter) Write(p []byte) (int, error) { return len(p), nil }
func (fakeWriter) Close() error                { fakeCloses.Add(1); return nil }

func TestSourceCreateRefusesWriterWithoutAbort(t *testing.T) {
	startManager(t)
	var id string
	jok(t, tSourceAdd("shimfake", `{"mode":"writable"}`), &id)
	before := fakeCloses.Load()
	w, msg := tSourceCreate(id, "x")
	if w != -1 || !strings.HasPrefix(msg, "unsupported:") {
		t.Fatalf("create = %d, %q", w, msg)
	}
	if fakeCloses.Load() != before {
		t.Error("closing the writer would commit an empty file")
	}
}

func TestSourceReadOnlyAndActions(t *testing.T) {
	startManager(t)
	var id string
	jok(t, tSourceAdd("shimfake", `{"mode":"readonly"}`), &id)
	wantErr(t, tSourceMkdir(id, "m"), "read_only:")
	if n, msg := tSourceCreate(id, "c"); n != -1 || !strings.HasPrefix(msg, "read_only:") {
		t.Errorf("create = %d, %q", n, msg)
	}

	var actions []source.Action
	jok(t, tSourceActions(id), &actions)
	if !slices.ContainsFunc(actions, func(a source.Action) bool { return a.ID == "go" }) {
		t.Errorf("actions = %+v", actions)
	}
	before := fakeActionRuns.Load()
	jok(t, tSourceRunAction(id, "go", `{"k":"v"}`), nil)
	if fakeActionRuns.Load() != before+1 {
		t.Error("the action did not run")
	}
	wantErr(t, tSourceRunAction(id, "go", "not json"), "")

	folderID := addFolder(t, t.TempDir())
	if r := tSourceActions(folderID); !strings.Contains(r, `"ok":[]`) {
		t.Errorf("no actions should be []: %s", r)
	}
	wantErr(t, tSourceRunAction(folderID, "go", ""), "unsupported:")
}
