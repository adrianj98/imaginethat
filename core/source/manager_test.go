package source_test

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/source/folder"
	"github.com/adrianm/imagethat/core/vault"
)

var typeSeq atomic.Int32

// mgrType is a registered fake type that counts its connections.
type mgrType struct {
	info     source.TypeInfo
	fields   []source.Field
	connects atomic.Int32
	failWith error
	mu       sync.Mutex
	seen     []map[string]string
}

func (m *mgrType) Info() source.TypeInfo  { return m.info }
func (m *mgrType) Fields() []source.Field { return m.fields }
func (m *mgrType) Connect(_ context.Context, cfg source.Config, _ source.Host) (source.Source, error) {
	m.connects.Add(1)
	m.mu.Lock()
	m.seen = append(m.seen, cfg.Values)
	m.mu.Unlock()
	if m.failWith != nil {
		return nil, m.failWith
	}
	return newFake(), nil
}

func newMgrType(t *testing.T, single bool) *mgrType {
	t.Helper()
	id := fmt.Sprintf("mgr-%d", typeSeq.Add(1))
	mt := &mgrType{
		info: source.TypeInfo{ID: id, Name: "Fake " + id, Icon: "ic", Section: source.SectionServers, Order: 950, SingleInstance: single},
		fields: []source.Field{
			{ID: "address", Label: "Address", Kind: source.FieldText, Required: true},
			{ID: "pw", Label: "Password", Kind: source.FieldPassword},
		},
	}
	source.Register(mt)
	return mt
}

type memHost struct {
	mu      sync.Mutex
	secrets map[string]string
	deleted []string
	getErr  error
	opened  []string
}

func newMemHost() *memHost { return &memHost{secrets: map[string]string{}} }

func (h *memHost) SecretGet(k string) (string, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.getErr != nil {
		return "", h.getErr
	}
	return h.secrets[k], nil
}
func (h *memHost) SecretSet(k, v string) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.secrets[k] = v
	return nil
}
func (h *memHost) SecretDelete(k string) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.deleted = append(h.deleted, k)
	delete(h.secrets, k)
	return nil
}
func (h *memHost) OpenURL(u string) { h.opened = append(h.opened, u) }

func newManager(t *testing.T, dir string, host source.Host) (*source.Manager, *[]source.Event) {
	t.Helper()
	var mu sync.Mutex
	var events []source.Event
	var m *source.Manager
	m, err := source.NewManager(dir, host, func(e source.Event) {
		m.Rows() // would deadlock if emit ran under the Manager's lock
		mu.Lock()
		events = append(events, e)
		mu.Unlock()
	})
	if err != nil {
		t.Fatal(err)
	}
	return m, &events
}

func rowByID(rows []source.Row, id string) (source.Row, bool) {
	for _, r := range rows {
		if r.SourceID == id {
			return r, true
		}
	}
	return source.Row{}, false
}

func TestSavedRoundTrip(t *testing.T) {
	ctx := context.Background()
	dir, host := t.TempDir(), newMemHost()
	mt := newMgrType(t, false)
	m, _ := newManager(t, dir, host)
	id, err := m.Add(ctx, mt.info.ID, map[string]string{"address": "a.example"})
	if err != nil {
		t.Fatal(err)
	}
	want := m.Rows()
	m2, _ := newManager(t, dir, host)
	got := m2.Rows()
	if len(got) != 1 || got[0] != want[0] || got[0].SourceID != id {
		t.Errorf("rows after reload = %+v, want %+v", got, want)
	}
	if got[0].Name != mt.info.Name || got[0].Icon != "ic" || got[0].Section != source.SectionServers || got[0].Status != "ready" || !got[0].Removable {
		t.Errorf("row = %+v", got[0])
	}
}

func TestNoSecretsInFile(t *testing.T) {
	ctx := context.Background()
	dir, host := t.TempDir(), newMemHost()
	mt := newMgrType(t, false)
	m, _ := newManager(t, dir, host)
	id, err := m.Add(ctx, mt.info.ID, map[string]string{"address": "a.example", "pw": "hunter2-secret"})
	if err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "sources.json"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "hunter2-secret") || strings.Contains(string(raw), `"pw"`) {
		t.Errorf("sources.json holds the password: %s", raw)
	}
	if host.secrets["source/"+id+"/pw"] != "hunter2-secret" {
		t.Errorf("secrets = %v", host.secrets)
	}

	// Connect saw the password on Add, and again after a reload.
	if mt.seen[0]["pw"] != "hunter2-secret" {
		t.Errorf("Add connected with %v", mt.seen[0])
	}
	m2, _ := newManager(t, dir, host)
	m2.Restore(ctx)
	if _, ok := m2.Source(id); !ok {
		t.Fatal("Source after reload not ok")
	}
	if got := mt.seen[len(mt.seen)-1]["pw"]; got != "hunter2-secret" {
		t.Errorf("reload connected with pw %q", got)
	}
}

func TestAddFailureSavesNothing(t *testing.T) {
	ctx := context.Background()
	dir, host := t.TempDir(), newMemHost()
	mt := newMgrType(t, false)
	mt.failWith = errors.New("no route")
	m, _ := newManager(t, dir, host)
	if _, err := m.Add(ctx, mt.info.ID, map[string]string{"address": "x", "pw": "p"}); err == nil {
		t.Fatal("Add succeeded")
	}
	if len(m.Rows()) != 0 || len(host.secrets) != 0 {
		t.Errorf("rows %v secrets %v after failed Add", m.Rows(), host.secrets)
	}
	if _, err := os.Stat(filepath.Join(dir, "sources.json")); err == nil {
		t.Error("sources.json written for a failed Add")
	}
	if _, err := m.Add(ctx, "no-such-type", nil); err == nil {
		t.Error("Add of unknown type succeeded")
	}
	mt.failWith = nil
	if _, err := m.Add(ctx, mt.info.ID, map[string]string{}); err == nil {
		t.Error("Add without a required value succeeded")
	}
}

func TestRestoreOpensNothing(t *testing.T) {
	ctx := context.Background()
	dir, host := t.TempDir(), newMemHost()
	mt := newMgrType(t, false)
	m, _ := newManager(t, dir, host)
	a, _ := m.Add(ctx, mt.info.ID, map[string]string{"address": "a"})
	b, _ := m.Add(ctx, mt.info.ID, map[string]string{"address": "b"})
	if err := m.SetLast(b, "x/y"); err != nil {
		t.Fatal(err)
	}
	mt.connects.Store(0)

	m2, _ := newManager(t, dir, host)
	m2.Restore(ctx)
	if n := mt.connects.Load(); n != 0 {
		t.Fatalf("Restore connected %d times", n)
	}
	if id, p := m2.Last(); id != b || p != "x/y" {
		t.Errorf("Last = %q %q", id, p)
	}
	if _, ok := m2.Source(b); !ok {
		t.Fatal("Source(b) not ok")
	}
	if _, ok := m2.Source(b); !ok {
		t.Fatal("Source(b) again not ok")
	}
	if n := mt.connects.Load(); n != 1 {
		t.Errorf("connects after two Source(b) = %d, want 1", n)
	}
	if _, ok := m2.Source(a); !ok || mt.connects.Load() != 2 {
		t.Errorf("Source(a) connects = %d", mt.connects.Load())
	}
	if _, ok := m2.Source("nope"); ok {
		t.Error("Source(nope) ok")
	}
}

func TestRestoreOfflineFolder(t *testing.T) {
	ctx := context.Background()
	dir, host := t.TempDir(), newMemHost()
	pics := filepath.Join(t.TempDir(), "pics")
	if err := os.Mkdir(pics, 0o755); err != nil {
		t.Fatal(err)
	}
	m, _ := newManager(t, dir, host)
	id, err := m.Add(ctx, "folder", map[string]string{"path": pics})
	if err != nil {
		t.Fatal(err)
	}
	if r, _ := rowByID(m.Rows(), id); r.Name != "pics" || r.Path != pics || r.Status != "ready" {
		t.Errorf("row = %+v", r)
	}
	if err := os.RemoveAll(pics); err != nil {
		t.Fatal(err)
	}

	m2, events := newManager(t, dir, host)
	m2.Restore(ctx)
	if r, _ := rowByID(m2.Rows(), id); r.Status != "offline" {
		t.Errorf("status = %q, want offline", r.Status)
	}
	if len(*events) == 0 || (*events)[len(*events)-1].Kind != "sidebar" {
		t.Errorf("events = %v", *events)
	}
	if _, ok := m2.Source(id); ok {
		t.Error("Source of a missing folder is ok")
	}
	if err := m2.Remove(ctx, id); err != nil {
		t.Fatal(err)
	}
	if len(m2.Rows()) != 0 {
		t.Error("row remains after Remove")
	}

	// It comes back when the folder does.
	if err := os.Mkdir(pics, 0o755); err != nil {
		t.Fatal(err)
	}
	id2, err := m2.Add(ctx, "folder", map[string]string{"path": pics})
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := m2.Source(id2); !ok {
		t.Error("Source after the folder returned is not ok")
	}
}

func TestDuplicateAddSelectsExisting(t *testing.T) {
	ctx := context.Background()
	host := newMemHost()
	m, _ := newManager(t, t.TempDir(), host)
	d := t.TempDir()
	first, err := m.Add(ctx, "folder", map[string]string{"path": d})
	if err != nil {
		t.Fatal(err)
	}
	again, err := m.Add(ctx, "folder", map[string]string{"path": d + "/../" + filepath.Base(d)})
	if err != nil || again != first {
		t.Errorf("Add same folder = %q, %v; want %q", again, err, first)
	}

	mt := newMgrType(t, false)
	s1, _ := m.Add(ctx, mt.info.ID, map[string]string{"address": "h", "pw": "one"})
	s2, err := m.Add(ctx, mt.info.ID, map[string]string{"address": "h", "pw": "two"})
	if err != nil || s2 != s1 {
		t.Errorf("Add same address = %q, %v; want %q", s2, err, s1)
	}
	s3, _ := m.Add(ctx, mt.info.ID, map[string]string{"address": "other"})
	if s3 == s1 {
		t.Error("different address reused the ID")
	}
	if n := len(m.Rows()); n != 3 {
		t.Errorf("rows = %d, want 3", n)
	}
}

func TestSingleInstance(t *testing.T) {
	ctx := context.Background()
	m, _ := newManager(t, t.TempDir(), newMemHost())
	mt := newMgrType(t, true)
	canAdd := func() bool {
		for _, tv := range m.Types() {
			if tv.ID == mt.info.ID {
				if len(tv.Fields) != 2 {
					t.Errorf("fields = %v", tv.Fields)
				}
				return tv.CanAdd
			}
		}
		t.Fatal("type not listed")
		return false
	}
	if !canAdd() {
		t.Fatal("CanAdd false before any")
	}
	id, err := m.Add(ctx, mt.info.ID, map[string]string{"address": "a"})
	if err != nil {
		t.Fatal(err)
	}
	if canAdd() {
		t.Error("CanAdd true after the first")
	}
	if _, err := m.Add(ctx, mt.info.ID, map[string]string{"address": "b"}); err == nil {
		t.Error("second SingleInstance Add succeeded")
	}
	if err := m.Remove(ctx, id); err != nil {
		t.Fatal(err)
	}
	if !canAdd() {
		t.Error("CanAdd false after Remove")
	}
}

func TestRemoveClearsLast(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	m, _ := newManager(t, dir, newMemHost())
	mt := newMgrType(t, false)
	id, _ := m.Add(ctx, mt.info.ID, map[string]string{"address": "a"})
	if err := m.SetLast(id, "p"); err != nil {
		t.Fatal(err)
	}
	if err := m.SetLast("nope", ""); err == nil {
		t.Error("SetLast of unknown ID succeeded")
	}
	if err := m.Remove(ctx, id); err != nil {
		t.Fatal(err)
	}
	if lid, lp := m.Last(); lid != "" || lp != "" {
		t.Errorf("Last = %q %q after Remove", lid, lp)
	}
	m2, _ := newManager(t, dir, newMemHost())
	if lid, _ := m2.Last(); lid != "" {
		t.Errorf("Last after reload = %q", lid)
	}
	if err := m.Remove(ctx, id); err == nil {
		t.Error("Remove of unknown ID succeeded")
	}
}

// vaultFolder makes a folder holding a vault "v", and returns the folder.
func vaultFolder(t *testing.T) string {
	t.Helper()
	parent := t.TempDir()
	vdir := filepath.Join(parent, "v")
	if err := os.Mkdir(vdir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := vault.Init(vault.NewLocalFS(vdir), testPassword); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(parent, "keep.txt"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	return parent
}

func TestUnlockVaultSavedPassword(t *testing.T) {
	ctx := context.Background()
	host := newMemHost()
	m, events := newManager(t, t.TempDir(), host)
	parent := vaultFolder(t)
	id, err := m.Add(ctx, "folder", map[string]string{"path": parent})
	if err != nil {
		t.Fatal(err)
	}
	key := func() string {
		s, _ := m.Source(id)
		return s.(interface{ VaultKey(string) string }).VaultKey("v")
	}()

	// Nothing saved and none given: wrong password, no vault.
	if _, err := m.UnlockVault(ctx, id, "v", "", false); errcode.Code(err) != errcode.WrongPassword {
		t.Errorf("no password: %v", err)
	}
	if _, err := m.UnlockVault(ctx, id, "v", "bad", true); errcode.Code(err) != errcode.WrongPassword {
		t.Errorf("bad password: %v", err)
	}
	if len(host.secrets) != 0 {
		t.Errorf("a wrong password was saved: %v", host.secrets)
	}

	// A good password is not saved unless asked.
	vid, err := m.UnlockVault(ctx, id, "v", testPassword, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(host.secrets) != 0 {
		t.Errorf("saved without save: %v", host.secrets)
	}
	if err := m.LockVault(vid); err != nil {
		t.Fatal(err)
	}
	if err := m.LockVault(vid); err == nil {
		t.Error("LockVault twice succeeded")
	}

	vid, err = m.UnlockVault(ctx, id, "v", testPassword, true)
	if err != nil {
		t.Fatal(err)
	}
	if host.secrets[key] != testPassword {
		t.Errorf("secrets = %v, want key %q", host.secrets, key)
	}
	if vid == id || vid == "" {
		t.Errorf("vault ID = %q", vid)
	}
	if _, ok := rowByID(m.Rows(), vid); ok {
		t.Error("vault has a sidebar row")
	}
	// The vault is a source of its own, and is not saved.
	if _, ok := m.Source(vid); !ok {
		t.Error("Source(vault) not ok")
	}
	if _, err := m.List(ctx, vid, ""); err != nil {
		t.Errorf("List(vault): %v", err)
	}
	if err := m.SetLast(vid, ""); err == nil {
		t.Error("SetLast accepted an unlocked vault")
	}
	if err := m.LockVault(vid); err != nil {
		t.Fatal(err)
	}
	if _, ok := m.Source(vid); ok {
		t.Error("Source(vault) ok after LockVault")
	}

	// The saved password opens it.
	vid, err = m.UnlockVault(ctx, id, "v", "", false)
	if err != nil {
		t.Fatalf("saved password: %v", err)
	}
	m.LockVault(vid)

	// A store failure is not a wrong password.
	host.getErr = errors.New("touch id cancelled")
	_, err = m.UnlockVault(ctx, id, "v", "", false)
	if err == nil || errcode.Code(err) == errcode.WrongPassword {
		t.Errorf("store failure gave %v", err)
	}
	host.getErr = nil
	if len(*events) == 0 {
		t.Error("no events")
	}
}

func TestListMarksVaultRoots(t *testing.T) {
	ctx := context.Background()
	m, _ := newManager(t, t.TempDir(), newMemHost())
	id, err := m.Add(ctx, "folder", map[string]string{"path": vaultFolder(t)})
	if err != nil {
		t.Fatal(err)
	}
	entries, err := m.List(ctx, id, "")
	if err != nil {
		t.Fatal(err)
	}
	marked := map[string]bool{}
	for _, e := range entries {
		marked[e.Name] = e.VaultRoot
	}
	if !marked["v"] || marked["keep.txt"] {
		t.Errorf("VaultRoot flags = %v", marked)
	}
	if _, err := m.List(ctx, "nope", ""); err == nil {
		t.Error("List of unknown source succeeded")
	}
}

func TestVaultAtRootShowsLocked(t *testing.T) {
	ctx := context.Background()
	dir, host := t.TempDir(), newMemHost()
	root := t.TempDir()
	if err := vault.Init(vault.NewLocalFS(root), testPassword); err != nil {
		t.Fatal(err)
	}
	m, _ := newManager(t, dir, host)
	id, err := m.Add(ctx, "folder", map[string]string{"path": root})
	if err != nil {
		t.Fatal(err)
	}
	status := func(m *source.Manager) source.Status {
		r, _ := rowByID(m.Rows(), id)
		return r.Status
	}
	if status(m) != "locked" {
		t.Errorf("status = %q, want locked", status(m))
	}
	raw, _ := os.ReadFile(filepath.Join(dir, "sources.json"))
	if !strings.Contains(string(raw), "_vaultRoot") {
		t.Errorf("sources.json lacks _vaultRoot: %s", raw)
	}

	// A new run knows without connecting.
	m2, _ := newManager(t, dir, host)
	m2.Restore(ctx)
	if status(m2) != "locked" {
		t.Errorf("status after reload = %q", status(m2))
	}
	vid, err := m2.UnlockVault(ctx, id, "", testPassword, false)
	if err != nil {
		t.Fatal(err)
	}
	if status(m2) != "ready" {
		t.Errorf("status unlocked = %q", status(m2))
	}
	if err := m2.LockVault(vid); err != nil {
		t.Fatal(err)
	}
	if status(m2) != "locked" {
		t.Errorf("status relocked = %q", status(m2))
	}
}

func TestRemoveReleasesVaultAndKeepsFiles(t *testing.T) {
	ctx := context.Background()
	host := newMemHost()
	m, _ := newManager(t, t.TempDir(), host)
	parent := vaultFolder(t)
	id, err := m.Add(ctx, "folder", map[string]string{"path": parent})
	if err != nil {
		t.Fatal(err)
	}
	vid, err := m.UnlockVault(ctx, id, "v", testPassword, true)
	if err != nil {
		t.Fatal(err)
	}
	vsrc, _ := m.Source(vid)
	if err := m.Remove(ctx, id); err != nil {
		t.Fatal(err)
	}
	if _, ok := m.Source(vid); ok {
		t.Error("vault still open after Remove")
	}
	if _, err := vsrc.List(ctx, ""); errcode.Code(err) != errcode.Closed {
		t.Errorf("closed vault List = %v, want closed", err)
	}
	for _, name := range []string{"keep.txt", "v/gocryptfs.conf"} {
		if _, err := os.Stat(filepath.Join(parent, name)); err != nil {
			t.Errorf("%s gone: %v", name, err)
		}
	}
	if len(host.deleted) != 0 || len(host.secrets) != 1 {
		t.Errorf("deleted %v, secrets %v: vault password must stay", host.deleted, host.secrets)
	}
}

func TestRemoveDeletesSourceSecrets(t *testing.T) {
	ctx := context.Background()
	host := newMemHost()
	m, _ := newManager(t, t.TempDir(), host)
	mt := newMgrType(t, false)
	id, _ := m.Add(ctx, mt.info.ID, map[string]string{"address": "a", "pw": "p"})
	if err := m.Remove(ctx, id); err != nil {
		t.Fatal(err)
	}
	if len(host.secrets) != 0 {
		t.Errorf("secrets left: %v", host.secrets)
	}
}

func TestEmitNeverUnderLock(t *testing.T) {
	// newManager's callback calls Rows; a held lock would deadlock here.
	ctx := context.Background()
	m, events := newManager(t, t.TempDir(), newMemHost())
	mt := newMgrType(t, false)
	id, _ := m.Add(ctx, mt.info.ID, map[string]string{"address": "a"})
	m.Source(id)
	m.Remove(ctx, id)
	n := 0
	for _, e := range *events {
		if e.Kind == "sidebar" {
			n++
		}
	}
	if n < 2 {
		t.Errorf("sidebar events = %d", n)
	}
}

func TestListReturnsStoreAndConnectErrors(t *testing.T) {
	ctx := context.Background()
	dir, host := t.TempDir(), newMemHost()
	mt := newMgrType(t, false)
	m, _ := newManager(t, dir, host)
	id, err := m.Add(ctx, mt.info.ID, map[string]string{"address": "a", "pw": "p"})
	if err != nil {
		t.Fatal(err)
	}
	m2, _ := newManager(t, dir, host)
	m2.Restore(ctx)

	storeErr := errors.New("touch id cancelled")
	host.getErr = storeErr
	if _, err := m2.List(ctx, id, ""); !errors.Is(err, storeErr) {
		t.Errorf("List with a failing store = %v", err)
	}
	if _, err := m2.UnlockVault(ctx, id, "", "x", false); !errors.Is(err, storeErr) {
		t.Errorf("UnlockVault with a failing store = %v", err)
	}
	if r, _ := rowByID(m2.Rows(), id); r.Status != "ready" {
		t.Errorf("status after store failure = %q, want ready", r.Status)
	}
	host.getErr = nil

	connErr := errors.New("tls: bad certificate")
	mt.failWith = connErr
	if _, err := m2.List(ctx, id, ""); !errors.Is(err, connErr) {
		t.Errorf("List with a failing Connect = %v", err)
	}
}

func TestUnlockOpenVaultChecksPassword(t *testing.T) {
	ctx := context.Background()
	host := newMemHost()
	m, _ := newManager(t, t.TempDir(), host)
	id, err := m.Add(ctx, "folder", map[string]string{"path": vaultFolder(t)})
	if err != nil {
		t.Fatal(err)
	}
	vid, err := m.UnlockVault(ctx, id, "v", testPassword, false)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := m.UnlockVault(ctx, id, "v", "wrong", false); errcode.Code(err) != errcode.WrongPassword {
		t.Errorf("wrong password on an open vault = %v", err)
	}
	again, err := m.UnlockVault(ctx, id, "v", testPassword, true)
	if err != nil || again != vid {
		t.Errorf("good password on an open vault = %q, %v; want %q", again, err, vid)
	}
	if len(host.secrets) != 1 {
		t.Errorf("password not saved: %v", host.secrets)
	}
	if again, err := m.UnlockVault(ctx, id, "v", "", false); err != nil || again != vid {
		t.Errorf("empty password on an open vault = %q, %v", again, err)
	}
}

var _ = folder.Default

// forgetType keeps a secret under a key of its own, as Drive does its token.
type forgetType struct {
	*mgrType
	forgot atomic.Int32
}

func (f *forgetType) Forget(source.Host) error {
	f.forgot.Add(1)
	return nil
}

func TestRemoveLetsTheTypeForgetItsSecrets(t *testing.T) {
	ft := &forgetType{mgrType: &mgrType{
		info: source.TypeInfo{ID: fmt.Sprintf("mgr-%d", typeSeq.Add(1)), Name: "Fake", Section: source.SectionServers, Order: 950},
	}}
	source.Register(ft)
	m, _ := newManager(t, t.TempDir(), newMemHost())
	id, err := m.Add(context.Background(), ft.info.ID, map[string]string{})
	if err != nil {
		t.Fatal(err)
	}
	if err := m.Remove(context.Background(), id); err != nil {
		t.Fatal(err)
	}
	if got := ft.forgot.Load(); got != 1 {
		t.Errorf("Forget called %d times, want 1", got)
	}
}
