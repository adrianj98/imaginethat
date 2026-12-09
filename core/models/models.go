// Package models downloads the optional AI model files the apps can use, and
// keeps track of which are installed.
//
// Nothing here runs unless the user asks for a model. The list of models is
// compiled in (manifest.json), so showing it makes no network request. Each
// file comes from a URL pinned to one commit and is accepted only when its
// SHA-256 matches the manifest; a download that stops is resumed from where it
// was. Only data is fetched (weights), never code.
package models

import (
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

//go:embed manifest.json
var manifestJSON []byte

// File is one file of a model.
type File struct {
	Name string `json:"name"`
	// Role is what the file is to the runtime: "diffusion", "llm" or "vae".
	Role   string `json:"role"`
	URL    string `json:"url"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

// Model is a set of files that together do one thing.
type Model struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Version string `json:"version"`
	// Does says what the model is for, in words for the user.
	Does       string `json:"does"`
	License    string `json:"license"`
	LicenseURL string `json:"licenseURL"`
	// Source is the host the files come from, shown before downloading.
	Source string `json:"source"`
	Files  []File `json:"files"`
}

// Size is the model's download size in bytes.
func (m Model) Size() int64 {
	var n int64
	for _, f := range m.Files {
		n += f.Size
	}
	return n
}

var (
	ErrUnknownModel = errors.New("models: no such model")
	// ErrNoSpace: the disk doesn't have room for the download.
	ErrNoSpace = errors.New("models: not enough free disk space")
	// ErrChecksum: a downloaded file isn't the one the manifest names. It has
	// been deleted.
	ErrChecksum = errors.New("models: the downloaded file is not the expected one")
	// ErrGone: the host no longer has the file.
	ErrGone = errors.New("models: the file is no longer available from its host")
	// ErrNotInstalled: the model hasn't been downloaded.
	ErrNotInstalled = errors.New("models: not installed")
)

// Catalog is the models this build knows about.
func Catalog() []Model {
	var m struct {
		Models []Model `json:"models"`
	}
	if err := json.Unmarshal(manifestJSON, &m); err != nil {
		panic("models: bad manifest: " + err.Error())
	}
	return m.Models
}

// Store is the folder models are kept in: <Dir>/<model id>/<version>/<file>.
type Store struct {
	Dir string
	// Models replaces the built-in catalog (tests).
	Models []Model
	// Client makes the requests; nil uses a default one.
	Client *http.Client
	// RetryWait is the pause before a retry, doubled up to 30 s; 0 means 1 s.
	RetryWait time.Duration
	// Stall is how long a download may deliver nothing before it is retried;
	// 0 means 60 s.
	Stall time.Duration
}

// Progress is told how a download is going. Either function may be nil.
type Progress struct {
	// Bytes reports bytes on disk so far and the model's total size.
	Bytes func(done, total int64)
	// Checking is called with true while a finished file is being checked
	// against its SHA-256, and false after.
	Checking func(bool)
}

// Status is a model and what is on disk for it.
type Status struct {
	Model
	Bytes     int64 `json:"bytes"`
	Installed bool  `json:"installed"`
	// OnDisk counts everything kept for the model, part-downloaded files too.
	OnDisk int64 `json:"onDisk"`
}

const (
	readyMarker = "ready"
	partSuffix  = ".part"
	// spaceMargin is kept free beyond the download itself.
	spaceMargin = 512 << 20
	userAgent   = "imagethat-models"
)

func (s *Store) catalog() []Model {
	if s.Models != nil {
		return s.Models
	}
	return Catalog()
}

func (s *Store) find(id string) (Model, error) {
	for _, m := range s.catalog() {
		if m.ID == id {
			return m, nil
		}
	}
	return Model{}, ErrUnknownModel
}

func (s *Store) modelDir(m Model) string { return filepath.Join(s.Dir, m.ID, m.Version) }

func (s *Store) installed(m Model) bool {
	dir := s.modelDir(m)
	if _, err := os.Stat(filepath.Join(dir, readyMarker)); err != nil {
		return false
	}
	for _, f := range m.Files {
		if st, err := os.Stat(filepath.Join(dir, f.Name)); err != nil || st.Size() != f.Size {
			return false
		}
	}
	return true
}

// Status lists every model in the catalog.
func (s *Store) Status() []Status {
	var out []Status
	for _, m := range s.catalog() {
		st := Status{Model: m, Bytes: m.Size(), Installed: s.installed(m)}
		filepath.Walk(filepath.Join(s.Dir, m.ID), func(_ string, info os.FileInfo, err error) error {
			if err == nil && info.Mode().IsRegular() {
				st.OnDisk += info.Size()
			}
			return nil
		})
		out = append(out, st)
	}
	return out
}

// Path is where an installed model's file with the given role is.
func (s *Store) Path(id, role string) (string, error) {
	m, err := s.find(id)
	if err != nil {
		return "", err
	}
	if !s.installed(m) {
		return "", ErrNotInstalled
	}
	for _, f := range m.Files {
		if f.Role == role {
			return filepath.Join(s.modelDir(m), f.Name), nil
		}
	}
	return "", fmt.Errorf("models: %s has no %s file", id, role)
}

// Remove deletes everything kept for a model, every version and any
// part-downloaded file.
func (s *Store) Remove(id string) error {
	m, err := s.find(id)
	if err != nil {
		return err
	}
	return os.RemoveAll(filepath.Join(s.Dir, m.ID))
}

// Download fetches a model's files, picking up any earlier attempt where it
// stopped. It returns nil once every file is in place and has been checked.
// Cancel ctx to stop; what was fetched is kept for the next attempt.
func (s *Store) Download(ctx context.Context, id string, p Progress) error {
	m, err := s.find(id)
	if err != nil {
		return err
	}
	dir := s.modelDir(m)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	if s.installed(m) {
		return nil
	}
	total := m.Size()
	have := func() int64 {
		var n int64
		for _, f := range m.Files {
			n += onDisk(dir, f)
		}
		return n
	}
	if free, ok := freeSpace(dir); ok && free < total-have()+spaceMargin {
		return fmt.Errorf("%w: %d MB more needed", ErrNoSpace, (total-have()+spaceMargin-free)>>20)
	}
	report := func() {
		if p.Bytes != nil {
			p.Bytes(have(), total)
		}
	}
	report()
	for _, f := range m.Files {
		if err := s.fetch(ctx, dir, f, p, report); err != nil {
			return err
		}
	}
	// Older versions of the model are no longer needed.
	if entries, err := os.ReadDir(filepath.Join(s.Dir, m.ID)); err == nil {
		for _, e := range entries {
			if e.Name() != m.Version {
				os.RemoveAll(filepath.Join(s.Dir, m.ID, e.Name()))
			}
		}
	}
	return os.WriteFile(filepath.Join(dir, readyMarker), []byte(m.Version+"\n"), 0o644)
}

// onDisk is how much of f has been fetched: its full size once in place, else
// the size of its part file.
func onDisk(dir string, f File) int64 {
	if st, err := os.Stat(filepath.Join(dir, f.Name)); err == nil && st.Size() == f.Size {
		return f.Size
	}
	if st, err := os.Stat(filepath.Join(dir, f.Name+partSuffix)); err == nil {
		return min(st.Size(), f.Size)
	}
	return 0
}

// retryable marks a failure worth another attempt, with the wait the host
// asked for, if any.
type retryable struct {
	err  error
	wait time.Duration
}

func (r retryable) Error() string { return r.err.Error() }
func (r retryable) Unwrap() error { return r.err }

func (s *Store) fetch(ctx context.Context, dir string, f File, p Progress, report func()) error {
	final := filepath.Join(dir, f.Name)
	part := final + partSuffix
	if st, err := os.Stat(final); err == nil && st.Size() == f.Size {
		return nil
	}
	wait := s.RetryWait
	if wait <= 0 {
		wait = time.Second
	}
	const attempts = 8
	for failures := 0; ; {
		before := onDisk(dir, f)
		err := s.fetchOnce(ctx, part, f, report)
		if err == nil {
			break
		}
		var again retryable
		if ctx.Err() != nil || !errors.As(err, &again) {
			return err
		}
		// An attempt that got somewhere doesn't count against the limit.
		if onDisk(dir, f) > before {
			failures = 0
		} else if failures++; failures >= attempts {
			return fmt.Errorf("models: %s: %w", f.Name, again.err)
		}
		pause := max(again.wait, min(wait<<min(failures, 5), 30*time.Second))
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(pause):
		}
	}
	if p.Checking != nil {
		p.Checking(true)
		defer p.Checking(false)
	}
	sum, err := hashFile(ctx, part)
	if err != nil {
		return err
	}
	if !strings.EqualFold(sum, f.SHA256) {
		os.Remove(part)
		report()
		return fmt.Errorf("%w: %s", ErrChecksum, f.Name)
	}
	return os.Rename(part, final)
}

// fetchOnce appends to the part file from where it ends until it is complete.
func (s *Store) fetchOnce(ctx context.Context, part string, f File, report func()) error {
	out, err := os.OpenFile(part, os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		return err
	}
	defer out.Close()
	st, err := out.Stat()
	if err != nil {
		return err
	}
	offset := st.Size()
	if offset > f.Size {
		offset = 0
	}
	if offset == f.Size {
		return nil
	}

	// A download that delivers nothing for a while is dropped and retried.
	stall := s.Stall
	if stall <= 0 {
		stall = 60 * time.Second
	}
	reqCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	watchdog := time.AfterFunc(stall, cancel)
	defer watchdog.Stop()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, f.URL, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", userAgent)
	if offset > 0 {
		req.Header.Set("Range", "bytes="+strconv.FormatInt(offset, 10)+"-")
	}
	client := s.Client
	if client == nil {
		client = http.DefaultClient
	}
	resp, err := client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return retryable{err: err}
	}
	defer resp.Body.Close()
	switch {
	case resp.StatusCode == http.StatusPartialContent && offset > 0:
	case resp.StatusCode == http.StatusOK:
		// The host sent the whole file; start over.
		offset = 0
	case resp.StatusCode == http.StatusRequestedRangeNotSatisfiable:
		// The part file doesn't fit the file the host has; start over.
		if err := out.Truncate(0); err != nil {
			return err
		}
		return retryable{err: errors.New("the host rejected the resume point")}
	case resp.StatusCode == http.StatusNotFound || resp.StatusCode == http.StatusGone:
		return fmt.Errorf("%w: %s", ErrGone, f.Name)
	case resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500:
		secs, _ := strconv.Atoi(resp.Header.Get("Retry-After"))
		return retryable{err: fmt.Errorf("the host answered %s", resp.Status), wait: time.Duration(secs) * time.Second}
	default:
		return fmt.Errorf("models: %s: the host answered %s", f.Name, resp.Status)
	}
	if err := out.Truncate(offset); err != nil {
		return err
	}
	if _, err := out.Seek(offset, io.SeekStart); err != nil {
		return err
	}
	buf := make([]byte, 1<<20)
	lastReport := time.Now()
	for offset < f.Size {
		n, rerr := resp.Body.Read(buf[:min(int64(len(buf)), f.Size-offset)])
		if n > 0 {
			watchdog.Reset(stall)
			if _, err := out.Write(buf[:n]); err != nil {
				return err
			}
			offset += int64(n)
			if time.Since(lastReport) > 200*time.Millisecond {
				lastReport = time.Now()
				report()
			}
		}
		if rerr != nil {
			report()
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if rerr == io.EOF && offset == f.Size {
				break
			}
			return retryable{err: fmt.Errorf("the download stopped early: %w", rerr)}
		}
	}
	report()
	return out.Sync()
}

func hashFile(ctx context.Context, path string) (string, error) {
	in, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer in.Close()
	h := sha256.New()
	buf := make([]byte, 4<<20)
	for {
		if err := ctx.Err(); err != nil {
			return "", err
		}
		n, err := in.Read(buf)
		h.Write(buf[:n])
		if err == io.EOF {
			return hex.EncodeToString(h.Sum(nil)), nil
		}
		if err != nil {
			return "", err
		}
	}
}
