package source

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"path"
	"slices"
	"sync"
	"time"

	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// CopyItem is one file to copy. The paths are in the sources' own namespaces;
// a source ID may be an unlocked vault's.
type CopyItem struct{ FromSource, FromPath, ToSource, ToPath string }

// ItemState is where one file of a batch is.
type ItemState string

const (
	ItemQueued    ItemState = "queued"
	ItemRunning   ItemState = "running"
	ItemDone      ItemState = "done"
	ItemSkipped   ItemState = "skipped" // already at the destination with the same size
	ItemFailed    ItemState = "failed"
	ItemCancelled ItemState = "cancelled"
)

// BatchItemStatus is one file of a batch as the Copies window draws it.
type BatchItemStatus struct {
	CopyItem
	State                ItemState
	Done, Total, Retries int64
	ErrorCode, Error     string
}

// BatchStatus is one batch. Finished means no item is queued or running.
type BatchStatus struct {
	ID       string
	Items    []BatchItemStatus
	Finished bool
}

const (
	// progressEvery is the most often a running copy emits a "copies" event.
	progressEvery = 250 * time.Millisecond
	// hiddenPartTag marks the temp name of a copy to a writer that cannot abort.
	hiddenPartTag = ".part-"
)

// removeWait is how long Remove waits for cancelled copies to stop before it
// closes the source anyway. Some sources ignore the context during a blocked
// write; the copy then fails on its own once the source is closed.
var removeWait = 5 * time.Second

type copyItem struct {
	CopyItem
	state    ItemState
	progress xfer.Progress
	// the numbers kept once the item stops, when progress is reset or stale
	done, total, retries int64
	code, msg            string
	cancel               context.CancelFunc // while running
	finished             chan struct{}      // closed when the running item stops
}

type batch struct {
	id       string
	items    []*copyItem
	cancel   context.CancelFunc
	finished bool
}

type copyState struct {
	mu      sync.Mutex
	seq     int
	batches []*batch
	dying   map[string]bool // sources removed or locked; nothing may start on them

	cacheSeq  int
	cacheJobs map[string]*cacheJob
}

func (c *copyState) dyingLocked(it *copyItem) bool {
	return c.dying[it.FromSource] || c.dying[it.ToSource]
}

func (m *Manager) copiesChanged(job string) {
	if m.emit != nil {
		m.emit(Event{Kind: "copies", Job: job})
	}
}

// StartCopy queues the files as one batch and starts copying them, one at a
// time, in order. It returns the batch ID.
func (m *Manager) StartCopy(items []CopyItem) (string, error) {
	if len(items) == 0 {
		return "", errors.New("source: nothing to copy")
	}
	ctx, cancel := context.WithCancel(context.Background())
	b := &batch{cancel: cancel}
	for _, it := range items {
		b.items = append(b.items, &copyItem{CopyItem: it, state: ItemQueued})
	}
	m.copies.mu.Lock()
	m.copies.seq++
	b.id = fmt.Sprintf("batch-%d", m.copies.seq)
	m.copies.batches = append(m.copies.batches, b)
	m.copies.mu.Unlock()
	m.copiesChanged(b.id)
	go m.runBatch(ctx, b)
	return b.id, nil
}

// Batches lists every batch, oldest first.
func (m *Manager) Batches() []BatchStatus {
	m.copies.mu.Lock()
	defer m.copies.mu.Unlock()
	out := make([]BatchStatus, 0, len(m.copies.batches))
	for _, b := range m.copies.batches {
		bs := BatchStatus{ID: b.id, Finished: b.finished, Items: make([]BatchItemStatus, 0, len(b.items))}
		for _, it := range b.items {
			st := BatchItemStatus{CopyItem: it.CopyItem, State: it.state, ErrorCode: it.code, Error: it.msg}
			if it.state == ItemRunning {
				st.Done, st.Total, st.Retries = it.progress.Snapshot()
			} else {
				st.Done, st.Total, st.Retries = it.done, it.total, it.retries
			}
			bs.Items = append(bs.Items, st)
		}
		out = append(out, bs)
	}
	return out
}

// CancelBatch stops the batch: the running file is abandoned and the queued
// ones are cancelled. Nothing is left under a final name.
func (m *Manager) CancelBatch(id string) {
	m.copies.mu.Lock()
	for _, b := range m.copies.batches {
		if b.id == id {
			cancelBatchLocked(b)
		}
	}
	m.copies.mu.Unlock()
	m.copiesChanged(id)
}

// CancelAll cancels every batch.
func (m *Manager) CancelAll() {
	m.copies.mu.Lock()
	for _, b := range m.copies.batches {
		cancelBatchLocked(b)
	}
	m.copies.mu.Unlock()
	m.copiesChanged("")
}

func cancelBatchLocked(b *batch) {
	b.cancel()
	for _, it := range b.items {
		if it.state == ItemQueued {
			it.state = ItemCancelled
		}
	}
}

// ClearFinished forgets the finished batches.
func (m *Manager) ClearFinished() {
	m.copies.mu.Lock()
	kept := m.copies.batches[:0]
	for _, b := range m.copies.batches {
		if !b.finished {
			kept = append(kept, b)
		}
	}
	clear(m.copies.batches[len(kept):])
	m.copies.batches = kept
	m.copies.mu.Unlock()
	m.copiesChanged("")
}

// RetryFailed queues the batch's failed files again and runs them. Cancelled
// and finished files are left alone. It is an error while the batch is still
// running.
func (m *Manager) RetryFailed(id string) error {
	m.copies.mu.Lock()
	var b *batch
	for _, c := range m.copies.batches {
		if c.id == id {
			b = c
		}
	}
	if b == nil {
		m.copies.mu.Unlock()
		return fmt.Errorf("source: no batch %s", id)
	}
	if !b.finished {
		m.copies.mu.Unlock()
		return fmt.Errorf("source: batch %s is still running", id)
	}
	retry := false
	for _, it := range b.items {
		if it.state == ItemFailed {
			it.state, it.code, it.msg = ItemQueued, "", ""
			it.done, it.total, it.retries = 0, 0, 0
			it.progress.Reset()
			retry = true
		}
	}
	if !retry {
		m.copies.mu.Unlock()
		return nil
	}
	ctx, cancel := context.WithCancel(context.Background())
	b.cancel, b.finished = cancel, false
	m.copies.mu.Unlock()
	m.copiesChanged(id)
	go m.runBatch(ctx, b)
	return nil
}

func (m *Manager) runBatch(ctx context.Context, b *batch) {
	for _, it := range b.items {
		m.copies.mu.Lock()
		if it.state != ItemQueued {
			m.copies.mu.Unlock()
			continue
		}
		if m.copies.dyingLocked(it) {
			it.state = ItemCancelled
			m.copies.mu.Unlock()
			m.copiesChanged(b.id)
			continue
		}
		ictx, cancel := context.WithCancel(ctx)
		it.cancel, it.finished = cancel, make(chan struct{})
		it.state = ItemRunning
		m.copies.mu.Unlock()
		m.copiesChanged(b.id)

		stop := m.watchProgress(b.id, it)
		skipped, size, err := m.copyOne(ictx, it)
		cancelled := ictx.Err() != nil
		cancel()
		stop()
		m.finishItem(it, skipped, size, err, cancelled)
		m.copiesChanged(b.id)
	}
	m.copies.mu.Lock()
	b.finished = true
	m.copies.mu.Unlock()
	m.copiesChanged(b.id)
}

// watchProgress emits "copies" events while it runs, a few times a second at
// most and only when the numbers moved. The returned func stops it.
func (m *Manager) watchProgress(job string, it *copyItem) (stop func()) {
	quit, stopped := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(stopped)
		t := time.NewTicker(progressEvery)
		defer t.Stop()
		var d0, t0, r0 int64
		for {
			select {
			case <-quit:
				return
			case <-t.C:
				d, tot, r := it.progress.Snapshot()
				if d != d0 || tot != t0 || r != r0 {
					d0, t0, r0 = d, tot, r
					m.copiesChanged(job)
				}
			}
		}
	}()
	return func() { close(quit); <-stopped }
}

func (m *Manager) finishItem(it *copyItem, skipped bool, size int64, err error, cancelled bool) {
	done, total, retries := it.progress.Snapshot()
	m.copies.mu.Lock()
	defer m.copies.mu.Unlock()
	it.done, it.total, it.retries = done, total, retries
	switch {
	case err != nil && (cancelled || errcode.Code(err) == errcode.Cancelled):
		it.state = ItemCancelled
	case err != nil:
		it.state, it.code, it.msg = ItemFailed, errcode.Code(err), err.Error()
	case skipped:
		it.state, it.done, it.total = ItemSkipped, size, size
	default:
		it.state, it.done, it.total = ItemDone, size, size
	}
	close(it.finished)
	it.cancel, it.finished = nil, nil
}

// cancelCopies marks the sources as going away, so nothing new starts on them,
// and cancels every queued or running file that reads from or writes to one of
// the sources and every cache job on one, then waits up to removeWait for the
// running ones to stop, so the caller can close the sources.
func (m *Manager) cancelCopies(sourceIDs []string) {
	touches := func(it *copyItem) bool {
		for _, id := range sourceIDs {
			if it.FromSource == id || it.ToSource == id {
				return true
			}
		}
		return false
	}
	var waits []chan struct{}
	changed := false
	m.copies.mu.Lock()
	if m.copies.dying == nil {
		m.copies.dying = map[string]bool{}
	}
	for _, id := range sourceIDs {
		m.copies.dying[id] = true
	}
	for _, b := range m.copies.batches {
		for _, it := range b.items {
			if !touches(it) {
				continue
			}
			switch it.state {
			case ItemQueued:
				it.state = ItemCancelled
				changed = true
			case ItemRunning:
				it.cancel()
				waits = append(waits, it.finished)
				changed = true
			}
		}
	}
	for _, j := range m.copies.cacheJobs {
		if slices.Contains(sourceIDs, j.source) {
			j.cancel()
			waits = append(waits, j.finished)
		}
	}
	m.copies.mu.Unlock()
	if changed {
		m.copiesChanged("")
	}
	if len(waits) == 0 {
		return
	}
	deadline := time.NewTimer(removeWait)
	defer deadline.Stop()
	for _, w := range waits {
		select {
		case <-w:
		case <-deadline.C:
			return
		}
	}
}

// vaultCopier is a writable vault: it copies in without a plaintext detour.
type vaultCopier interface {
	copyIn(ctx context.Context, p string, open xfer.Opener, opts xfer.Options) (int64, error)
}

// copyOne copies one file. skipped is true when the same file was already
// there. size is the file's size once known.
func (m *Manager) copyOne(ctx context.Context, it *copyItem) (skipped bool, size int64, err error) {
	from, err := m.copySource(ctx, it.FromSource)
	if err != nil {
		return false, 0, err
	}
	to, err := m.Open(ctx, it.ToSource)
	if err != nil {
		return false, 0, err
	}
	open := func() (xfer.Source, error) { return from.Open(ctx, it.FromPath) }
	opts := xfer.Options{Progress: &it.progress, Permanent: vault.PermanentErrors}
	r := xfer.NewReader(ctx, open, opts)
	defer r.Close()
	size, err = r.Size()
	if err != nil {
		return false, 0, err
	}

	// Create overwrites, so look first.
	existing, found, err := destinationSize(ctx, to, it.ToPath)
	if err != nil {
		return false, size, err
	}
	if found {
		if existing == size {
			return true, size, nil
		}
		return false, size, fmt.Errorf("%w: %s is already there with a different size", vault.ErrExists, path.Base(it.ToPath))
	}

	if vc, ok := to.(vaultCopier); ok {
		r.Close() // CopyIn reads through a Reader of its own
		_, err = vc.copyIn(ctx, it.ToPath, open, opts)
		return false, size, err
	}
	w, ok := to.(Writer)
	if !ok {
		return false, size, fmt.Errorf("%w: this source cannot be written", vault.ErrReadOnlyBackend)
	}
	return false, size, writeThrough(ctx, w, it.ToPath, r, size)
}

// destinationSize is the size of the file at p in s, if there is one. A folder
// of that name counts as found, with size -1, so it never matches.
func destinationSize(ctx context.Context, s Source, p string) (size int64, found bool, err error) {
	dir := path.Dir(p)
	if dir == "." {
		dir = ""
	}
	entries, err := s.List(ctx, dir)
	if errcode.Code(err) == errcode.NotFound {
		return 0, false, nil
	}
	if err != nil {
		return 0, false, err
	}
	for _, e := range entries {
		if e.Name == path.Base(p) {
			if e.Kind == KindDir {
				return -1, true, nil
			}
			return e.Size, true, nil
		}
	}
	return 0, false, nil
}

// writeThrough streams r into a new file at p. It writes to a hidden name
// beside p and renames it onto p once complete, so nothing partial is ever
// under the final name (the same-name check already ran, so p is free). On
// failure a writer that can Abort is aborted; any other is closed and its
// hidden file deleted.
func writeThrough(ctx context.Context, w Writer, p string, r io.Reader, size int64) error {
	tmp := hiddenName(p)
	wc, err := w.Create(ctx, tmp)
	if err != nil {
		return err
	}
	discard := func() {
		if ab, ok := wc.(Aborter); ok {
			ab.Abort()
			return
		}
		ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
		defer cancel()
		w.Delete(ctx, tmp)
	}
	if err := stream(wc, r, size); err != nil {
		if _, ok := wc.(Aborter); !ok {
			wc.Close() // a writer that cannot abort still has to be released
		}
		discard()
		return err
	}
	if err := wc.Close(); err != nil {
		discard()
		return err
	}
	if err := w.Rename(ctx, tmp, p); err != nil {
		ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
		defer cancel()
		w.Delete(ctx, tmp)
		return err
	}
	return nil
}

func stream(dst io.Writer, r io.Reader, size int64) error {
	n, err := io.Copy(dst, r)
	if err != nil {
		return err
	}
	if n != size {
		return fmt.Errorf("copy: wrote %d of %d bytes: %w", n, size, xfer.ErrTruncated)
	}
	return nil
}

// hiddenName is a dot-file name beside p that nothing else will use.
func hiddenName(p string) string {
	var b [4]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err) // the system has no randomness
	}
	return path.Join(path.Dir(p), "."+path.Base(p)+hiddenPartTag+hex.EncodeToString(b[:]))
}
