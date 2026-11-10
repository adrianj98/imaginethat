package source

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"

	"github.com/adrianm/imagethat/core/vault"
)

const (
	sourcesFile = "sources.json"
	// vaultRootKey is the Config key that records a source whose root holds a
	// vault, so the next launch can show it locked without connecting.
	vaultRootKey = "_vaultRoot"
)

// Saved is one source the user has added. Config holds the non-secret values
// of its type's Fields; secrets are in the Host's store.
type Saved struct {
	ID     string            `json:"id"`
	TypeID string            `json:"type"`
	Name   string            `json:"name"`
	Config map[string]string `json:"config,omitempty"`
}

// Status is how a sidebar row is drawn.
type Status string

const (
	StatusReady      Status = "ready"
	StatusOffline    Status = "offline"
	StatusLocked     Status = "locked"
	StatusConnecting Status = "connecting"
)

// Row is one saved source in the sidebar.
type Row struct {
	SourceID, Name, Path, Icon string
	Section                    Section
	Status                     Status
	Removable                  bool
}

// Event tells the app something changed. Kind "sidebar" means Rows changed.
type Event struct {
	Kind          string
	SourceID, Job string
	Message       string
}

// TypeView is a source type as the Add Source screen shows it.
type TypeView struct {
	TypeInfo
	Fields []Field
	CanAdd bool
}

// Manager owns the saved sources, the open connections, the unlocked vaults
// and the data behind the sidebar. It is safe for concurrent use. The emit
// function is never called with the Manager's lock held.
type Manager struct {
	dir  string
	host Host
	emit func(Event)

	mu         sync.Mutex
	saved      []Saved
	last       location
	handles    map[string]Source // connected saved sources
	vaults     map[string]*openVault
	offline    map[string]bool // result of the latest availability check
	connecting map[string]bool

	copies copyState
	thumbs thumbState
}

type location struct {
	ID   string `json:"id"`
	Path string `json:"path"`
}

// openVault is an unlocked vault. It lives in memory only.
type openVault struct {
	parent string // the saved source it was opened on
	root   string
	src    Source
}

type fileData struct {
	Sources []Saved  `json:"sources"`
	Last    location `json:"last"`
}

// NewManager loads the saved sources from dir. Nothing is connected.
func NewManager(dir string, host Host, emit func(Event)) (*Manager, error) {
	m := &Manager{
		dir: dir, host: host, emit: emit,
		handles:    map[string]Source{},
		vaults:     map[string]*openVault{},
		offline:    map[string]bool{},
		connecting: map[string]bool{},
	}
	raw, err := os.ReadFile(filepath.Join(dir, sourcesFile))
	if errors.Is(err, os.ErrNotExist) {
		return m, nil
	}
	if err != nil {
		return nil, err
	}
	var fd fileData
	if err := json.Unmarshal(raw, &fd); err != nil {
		return nil, fmt.Errorf("source: reading %s: %w", sourcesFile, err)
	}
	m.saved, m.last = fd.Sources, fd.Last
	return m, nil
}

func (m *Manager) changed(id string) {
	if m.emit != nil {
		m.emit(Event{Kind: "sidebar", SourceID: id})
	}
}

// writeFile saves fd by temp file and rename.
func (m *Manager) writeFile(fd fileData) error {
	if fd.Sources == nil {
		fd.Sources = []Saved{}
	}
	raw, err := json.MarshalIndent(fd, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(m.dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(m.dir, ".sources-*.tmp")
	if err != nil {
		return err
	}
	_, werr := tmp.Write(raw)
	if cerr := tmp.Close(); werr == nil {
		werr = cerr
	}
	if werr == nil {
		werr = os.Rename(tmp.Name(), filepath.Join(m.dir, sourcesFile))
	}
	if werr != nil {
		os.Remove(tmp.Name())
	}
	return werr
}

// Types lists the source types for the Add Source screen.
func (m *Manager) Types() []TypeView {
	m.mu.Lock()
	have := map[string]bool{}
	for _, s := range m.saved {
		have[s.TypeID] = true
	}
	m.mu.Unlock()
	var out []TypeView
	for _, t := range Types() {
		info := t.Info()
		out = append(out, TypeView{TypeInfo: info, Fields: t.Fields(), CanAdd: !(info.SingleInstance && have[info.ID])})
	}
	return out
}

func newID(prefix string) string {
	b := make([]byte, 8)
	if _, err := rand.Read(b); err != nil {
		panic(err) // the system has no randomness
	}
	return prefix + hex.EncodeToString(b)
}

func secretKey(id, field string) string { return "source/" + id + "/" + field }

// split separates the values of t's fields into plain and secret ones.
// Values for fields t does not have are dropped.
func split(t Type, values map[string]string) (plain, secret map[string]string) {
	plain, secret = map[string]string{}, map[string]string{}
	for _, f := range t.Fields() {
		v, ok := values[f.ID]
		if !ok || v == "" {
			continue
		}
		if f.Kind == FieldPassword {
			secret[f.ID] = v
		} else {
			plain[f.ID] = v
		}
	}
	return plain, secret
}

func normalized(t Type, plain map[string]string) map[string]string {
	if n, ok := t.(Normalizer); ok {
		return n.Normalize(plain)
	}
	return plain
}

func sameValues(a, b map[string]string) bool {
	count := func(m map[string]string) (n int) {
		for k := range m {
			if !strings.HasPrefix(k, "_") {
				n++
			}
		}
		return n
	}
	if count(a) != count(b) {
		return false
	}
	for k, v := range a {
		if !strings.HasPrefix(k, "_") && b[k] != v {
			return false
		}
	}
	return true
}

// findDuplicate returns the saved source of typeID with the same values as
// plain (already normalised), or "".
func (m *Manager) findDuplicate(t Type, plain map[string]string) string {
	for _, s := range m.saved {
		if s.TypeID == t.Info().ID && sameValues(normalized(t, s.Config), plain) {
			return s.ID
		}
	}
	return ""
}

func (m *Manager) hasType(typeID string) bool {
	for _, s := range m.saved {
		if s.TypeID == typeID {
			return true
		}
	}
	return false
}

// Add connects a new source of typeID and saves it. A source of the same type
// with the same values is not added twice; its ID is returned instead. If it
// cannot connect, nothing is saved.
func (m *Manager) Add(ctx context.Context, typeID string, values map[string]string) (string, error) {
	t, ok := Lookup(typeID)
	if !ok {
		return "", fmt.Errorf("source: unknown type %q", typeID)
	}
	info := t.Info()
	for _, f := range t.Fields() {
		if f.Required && f.Kind != FieldSignIn && values[f.ID] == "" {
			return "", fmt.Errorf("source: %s is required", f.Label)
		}
	}
	plain, secret := split(t, values)
	plain = normalized(t, plain)

	check := func() (existing string, err error) {
		if info.SingleInstance && m.hasType(typeID) {
			return "", fmt.Errorf("source: only one %s can be added", info.Name)
		}
		return m.findDuplicate(t, plain), nil
	}
	m.mu.Lock()
	existing, err := check()
	m.mu.Unlock()
	if err != nil || existing != "" {
		return existing, err
	}

	id := newID("src-")
	all := map[string]string{}
	for k, v := range plain {
		all[k] = v
	}
	for k, v := range secret {
		all[k] = v
	}
	src, err := t.Connect(ctx, Config{ID: id, Values: all}, m.host)
	if err != nil {
		return "", err
	}
	if vs, ok := src.(VaultStorage); ok {
		if fs, err := vs.VaultFS(""); err == nil {
			if _, err := fs.FileSize(vaultConfName); err == nil {
				plain[vaultRootKey] = ""
			}
		}
	}
	name := info.Name
	if n, ok := t.(Namer); ok {
		if dn := n.DisplayName(Config{ID: id, Values: plain}); dn != "" {
			name = dn
		}
	}
	sv := Saved{ID: id, TypeID: typeID, Name: name, Config: plain}

	var stored []string
	undo := func() {
		src.Close()
		for _, k := range stored {
			m.host.SecretDelete(k)
		}
	}
	for field, v := range secret {
		if err := m.host.SecretSet(secretKey(id, field), v); err != nil {
			undo()
			return "", err
		}
		stored = append(stored, secretKey(id, field))
	}

	m.mu.Lock()
	existing, err = check() // another Add may have won while we connected
	if err != nil || existing != "" {
		m.mu.Unlock()
		undo()
		return existing, err
	}
	saved := append(append([]Saved(nil), m.saved...), sv)
	if err := m.writeFile(fileData{Sources: saved, Last: m.last}); err != nil {
		m.mu.Unlock()
		undo()
		return "", err
	}
	m.saved = saved
	m.handles[id] = src
	m.mu.Unlock()
	m.changed(id)
	return id, nil
}

// available is the cheap local check for sv, with no lock held.
func (m *Manager) available(sv Saved) bool {
	t, ok := Lookup(sv.TypeID)
	if !ok {
		return false
	}
	if a, ok := t.(Availability); ok {
		return a.Available(Config{ID: sv.ID, Values: sv.Config})
	}
	return true
}

// Restore checks which saved sources can be reached and updates their rows.
// It connects nothing; Source does that when the app first uses a source.
func (m *Manager) Restore(ctx context.Context) {
	m.mu.Lock()
	saved := append([]Saved(nil), m.saved...)
	m.mu.Unlock()
	status := map[string]bool{}
	for _, sv := range saved {
		status[sv.ID] = !m.available(sv)
	}
	m.mu.Lock()
	for id, off := range status {
		m.offline[id] = off
	}
	m.mu.Unlock()
	m.changed("")
}

func (m *Manager) find(id string) (Saved, bool) {
	for _, s := range m.saved {
		if s.ID == id {
			return s, true
		}
	}
	return Saved{}, false
}

// Rows lists the saved sources for the sidebar.
func (m *Manager) Rows() []Row {
	m.mu.Lock()
	defer m.mu.Unlock()
	rows := make([]Row, 0, len(m.saved))
	for _, sv := range m.saved {
		r := Row{SourceID: sv.ID, Name: sv.Name, Status: StatusReady, Removable: true}
		if t, ok := Lookup(sv.TypeID); ok {
			info := t.Info()
			r.Icon, r.Section = info.Icon, info.Section
			for _, f := range t.Fields() {
				if f.Kind == FieldFolder {
					r.Path = sv.Config[f.ID]
					break
				}
			}
		}
		switch {
		case m.connecting[sv.ID]:
			r.Status = StatusConnecting
		case m.offline[sv.ID]:
			r.Status = StatusOffline
		case m.lockedLocked(sv):
			r.Status = StatusLocked
		}
		rows = append(rows, r)
	}
	return rows
}

// lockedLocked reports whether sv's root holds a vault that is not unlocked.
// The caller holds m.mu.
func (m *Manager) lockedLocked(sv Saved) bool {
	root, ok := sv.Config[vaultRootKey]
	if !ok {
		return false
	}
	for _, v := range m.vaults {
		if v.parent == sv.ID && cleanRoot(v.root) == cleanRoot(root) {
			return false
		}
	}
	return true
}

func cleanRoot(root string) string { return strings.Trim(path.Clean("/"+root), "/") }

// Source returns the connected source for id, connecting it the first time.
// It returns false for an ID it does not know, a source that is offline, or
// one that fails to connect. An ID from UnlockVault returns that vault.
func (m *Manager) Source(id string) (Source, bool) {
	s, err := m.Open(context.Background(), id)
	return s, err == nil
}

// Open is Source with the reason it failed. A failed secret store or Connect
// gives that error itself, so its errcode reaches the app.
func (m *Manager) Open(ctx context.Context, id string) (Source, error) {
	if id == LocalID {
		return nil, errLocalCopyOnly
	}
	m.mu.Lock()
	if v, ok := m.vaults[id]; ok {
		m.mu.Unlock()
		return v.src, nil
	}
	sv, ok := m.find(id)
	m.mu.Unlock()
	if !ok {
		return nil, fmt.Errorf("source: no source %s", id)
	}

	avail := m.available(sv)
	m.mu.Lock()
	changed := m.offline[id] == avail
	m.offline[id] = !avail
	h := m.handles[id]
	m.mu.Unlock()
	if changed {
		m.changed(id)
	}
	if !avail {
		return nil, fmt.Errorf("source: %s is not available", sv.Name)
	}
	if h != nil {
		return h, nil
	}
	return m.connect(ctx, sv)
}

func (m *Manager) connect(ctx context.Context, sv Saved) (Source, error) {
	t, _ := Lookup(sv.TypeID)
	m.mu.Lock()
	m.connecting[sv.ID] = true
	m.mu.Unlock()
	m.changed(sv.ID)

	vals, err := m.loadValues(t, sv)
	var src Source
	storeFailed := err != nil // a failed store says nothing about the source
	if err == nil {
		src, err = t.Connect(ctx, Config{ID: sv.ID, Values: vals}, m.host)
	}

	m.mu.Lock()
	delete(m.connecting, sv.ID)
	_, stillSaved := m.find(sv.ID)
	if err != nil || !stillSaved {
		if !storeFailed {
			m.offline[sv.ID] = stillSaved
		}
		m.mu.Unlock()
		if err == nil {
			src.Close()
			err = fmt.Errorf("source: no source %s", sv.ID)
		}
		m.changed(sv.ID)
		return nil, err
	}
	if existing, ok := m.handles[sv.ID]; ok { // a concurrent open won
		m.mu.Unlock()
		src.Close()
		m.changed(sv.ID)
		return existing, nil
	}
	m.handles[sv.ID] = src
	m.mu.Unlock()
	m.changed(sv.ID)
	return src, nil
}

// loadValues is sv's config with its secrets read back in.
func (m *Manager) loadValues(t Type, sv Saved) (map[string]string, error) {
	vals := map[string]string{}
	for k, v := range sv.Config {
		vals[k] = v
	}
	for _, f := range t.Fields() {
		if f.Kind != FieldPassword {
			continue
		}
		v, err := m.host.SecretGet(secretKey(sv.ID, f.ID))
		if err != nil {
			return nil, err
		}
		if v != "" {
			vals[f.ID] = v
		}
	}
	return vals, nil
}

// List lists path in the source id, marking the folders that hold vaults.
// Every listing goes through it.
func (m *Manager) List(ctx context.Context, id, p string) ([]Entry, error) {
	s, err := m.Open(ctx, id)
	if err != nil {
		return nil, err
	}
	entries, err := s.List(ctx, p)
	if err != nil {
		return nil, err
	}
	return MarkVaultRoots(ctx, s, p, entries), nil
}

// Remove forgets the source and closes it and every vault opened on it. It
// deletes no files and no saved vault passwords; it does delete the source's
// own secrets.
func (m *Manager) Remove(ctx context.Context, id string) error {
	if id == LocalID {
		return errLocalCopyOnly
	}
	// Stop the copies before the handles go, so none is left to fail with
	// not-found instead of ending cancelled.
	m.mu.Lock()
	_, ok := m.find(id)
	pre := []string{id}
	for vid, v := range m.vaults {
		if v.parent == id {
			pre = append(pre, vid)
		}
	}
	m.mu.Unlock()
	if !ok {
		return fmt.Errorf("source: no source %s", id)
	}
	m.cancelCopies(pre)

	m.mu.Lock()
	sv, ok := m.find(id)
	if !ok {
		m.mu.Unlock()
		return fmt.Errorf("source: no source %s", id)
	}
	var kept []Saved
	for _, s := range m.saved {
		if s.ID != id {
			kept = append(kept, s)
		}
	}
	last := m.last
	if last.ID == id {
		last = location{}
	}
	if err := m.writeFile(fileData{Sources: kept, Last: last}); err != nil {
		m.mu.Unlock()
		return err
	}
	m.saved, m.last = kept, last
	var closers []Source
	affected := []string{id}
	for vid, v := range m.vaults {
		if v.parent == id {
			affected = append(affected, vid)
			closers = append(closers, v.src)
			delete(m.vaults, vid)
		}
	}
	if h, ok := m.handles[id]; ok {
		closers = append(closers, h)
	}
	delete(m.handles, id)
	delete(m.offline, id)
	m.mu.Unlock()

	m.cancelCopies(affected) // catches a vault unlocked since the first pass
	for _, c := range closers {
		c.Close()
	}
	m.closeThumbs(affected)
	var err error
	if t, ok := Lookup(sv.TypeID); ok {
		for _, f := range t.Fields() {
			if f.Kind == FieldPassword {
				if derr := m.host.SecretDelete(secretKey(id, f.ID)); derr != nil && err == nil {
					err = derr
				}
			}
		}
		if f, ok := t.(Forgetter); ok {
			if derr := f.Forget(m.host); derr != nil && err == nil {
				err = derr
			}
		}
	}
	m.changed(id)
	return err
}

// UnlockVault opens the vault at root in source id and returns an ID for it,
// usable with Source, List and LockVault. The ID is never saved. An empty
// password means the saved one; none saved, or a wrong one, is a
// wrong-password error. With save, a good password is saved for next time.
func (m *Manager) UnlockVault(ctx context.Context, id, root, password string, save bool) (string, error) {
	m.mu.Lock()
	existing := ""
	for vid, v := range m.vaults {
		if v.parent == id && cleanRoot(v.root) == cleanRoot(root) {
			existing = vid
		}
	}
	_, saved := m.find(id)
	m.mu.Unlock()
	if !saved {
		return "", fmt.Errorf("source: no source %s", id)
	}
	if existing != "" && password == "" {
		return existing, nil
	}
	parent, err := m.Open(ctx, id)
	if err != nil {
		return "", err
	}
	keyer, hasKey := parent.(interface{ VaultKey(string) string })
	key := ""
	if hasKey {
		key = keyer.VaultKey(root)
	}
	if password == "" {
		if !hasKey {
			return "", fmt.Errorf("%w: no saved password", vault.ErrWrongPassword)
		}
		pw, err := m.host.SecretGet(key)
		if err != nil {
			return "", err
		}
		if pw == "" {
			return "", fmt.Errorf("%w: no saved password", vault.ErrWrongPassword)
		}
		password = pw
		save = false
	}
	src, err := Unlock(ctx, parent, root, password)
	if err != nil {
		return "", err
	}
	if save && hasKey {
		if err := m.host.SecretSet(key, password); err != nil {
			src.Close()
			return "", err
		}
	}
	vid := newID("vault-")
	m.mu.Lock()
	if _, still := m.find(id); !still {
		m.mu.Unlock()
		src.Close()
		return "", fmt.Errorf("source: no source %s", id)
	}
	for evid, v := range m.vaults { // already open: keep that one
		if v.parent == id && cleanRoot(v.root) == cleanRoot(root) {
			m.mu.Unlock()
			src.Close()
			return evid, nil
		}
	}
	m.vaults[vid] = &openVault{parent: id, root: root, src: src}
	m.mu.Unlock()
	m.changed(id)
	return vid, nil
}

// LockVault closes an unlocked vault.
func (m *Manager) LockVault(id string) error {
	m.mu.Lock()
	_, ok := m.vaults[id]
	m.mu.Unlock()
	if !ok {
		return fmt.Errorf("source: no unlocked vault %s", id)
	}
	m.cancelCopies([]string{id})
	m.mu.Lock()
	v, ok := m.vaults[id]
	delete(m.vaults, id)
	m.mu.Unlock()
	if !ok {
		return fmt.Errorf("source: no unlocked vault %s", id)
	}
	err := v.src.Close()
	m.closeThumbs([]string{id})
	m.changed(v.parent)
	return err
}

// SetLast records the location the app should open at next launch.
func (m *Manager) SetLast(id, p string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if _, ok := m.find(id); !ok {
		return fmt.Errorf("source: no source %s", id)
	}
	loc := location{ID: id, Path: p}
	if err := m.writeFile(fileData{Sources: m.saved, Last: loc}); err != nil {
		return err
	}
	m.last = loc
	return nil
}

// Last is the location to open at launch, or "" if there is none.
func (m *Manager) Last() (id, p string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if _, ok := m.find(m.last.ID); !ok {
		return "", ""
	}
	return m.last.ID, m.last.Path
}
