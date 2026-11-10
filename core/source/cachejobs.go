package source

import (
	"context"
	"errors"
	"fmt"

	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// cacheJob is one file being kept for offline use.
type cacheJob struct {
	source   string
	cancel   context.CancelFunc
	progress xfer.Progress
	finished chan struct{} // closed when the job stops
}

// Cacher returns the source's offline capability. An error wrapping
// errors.ErrUnsupported means the source has none.
func (m *Manager) Cacher(ctx context.Context, id string) (Cacher, error) {
	s, err := m.Open(ctx, id)
	if err != nil {
		return nil, err
	}
	c, ok := s.(Cacher)
	if !ok {
		return nil, fmt.Errorf("source %s cannot keep files offline: %w", id, errors.ErrUnsupported)
	}
	return c, nil
}

// CanCache reports whether caching a file of the source would keep a local
// copy.
func (m *Manager) CanCache(ctx context.Context, id string) (bool, error) {
	c, err := m.Cacher(ctx, id)
	if errors.Is(err, errors.ErrUnsupported) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if cs, ok := c.(CacheSupport); ok {
		return cs.CanCache(), nil
	}
	return true, nil
}

// StartCache starts keeping the file for offline use and returns the job's
// ID. A "cache" event with that Job ends it; its Message is empty on success
// and the error otherwise. Removing or locking the source cancels the job.
func (m *Manager) StartCache(ctx context.Context, sourceID, p string) (string, error) {
	c, err := m.Cacher(ctx, sourceID)
	if err != nil {
		return "", err
	}
	jctx, cancel := context.WithCancel(context.Background())
	j := &cacheJob{source: sourceID, cancel: cancel, finished: make(chan struct{})}
	m.copies.mu.Lock()
	if m.copies.dying[sourceID] {
		m.copies.mu.Unlock()
		cancel()
		return "", fmt.Errorf("source %s is going away: %w", sourceID, context.Canceled)
	}
	m.copies.cacheSeq++
	id := fmt.Sprintf("cache-%d", m.copies.cacheSeq)
	if m.copies.cacheJobs == nil {
		m.copies.cacheJobs = map[string]*cacheJob{}
	}
	m.copies.cacheJobs[id] = j
	m.copies.mu.Unlock()

	go func() {
		err := c.Cache(jctx, p, xfer.Options{Progress: &j.progress, Permanent: vault.PermanentErrors})
		cancel()
		m.copies.mu.Lock()
		delete(m.copies.cacheJobs, id)
		m.copies.mu.Unlock()
		close(j.finished)
		if m.emit != nil {
			e := Event{Kind: "cache", SourceID: sourceID, Job: id}
			if err != nil {
				e.Message = errcode.Message(err)
			}
			m.emit(e)
		}
	}()
	return id, nil
}

// CacheProgress reports a running job's bytes done and total and its retries.
// ok is false once the job has ended.
func (m *Manager) CacheProgress(id string) (done, total, retries int64, ok bool) {
	m.copies.mu.Lock()
	j, ok := m.copies.cacheJobs[id]
	m.copies.mu.Unlock()
	if !ok {
		return 0, 0, 0, false
	}
	done, total, retries = j.progress.Snapshot()
	return done, total, retries, true
}

// CancelCache stops a job, if it is still running.
func (m *Manager) CancelCache(id string) {
	m.copies.mu.Lock()
	defer m.copies.mu.Unlock()
	if j, ok := m.copies.cacheJobs[id]; ok {
		j.cancel()
	}
}
