package source_test

import (
	"context"
	"errors"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/source"
	"github.com/adrianm/imagethat/core/xfer"
)

// jobCacher reads the first bytes of the file through its options, says so,
// and then waits to be cancelled.
type jobCacher struct {
	*fake
	reached chan struct{}
}

func newJobCacher(t *testing.T) *jobCacher {
	t.Helper()
	c := &jobCacher{fake: newFake(), reached: make(chan struct{})}
	c.Seed("a.bin", pattern(4096))
	return c
}

func (c *jobCacher) Cache(ctx context.Context, p string, opts xfer.Options) error {
	r := xfer.NewReader(ctx, func() (xfer.Source, error) { return c.fake.Open(ctx, p) }, opts)
	defer r.Close()
	if _, err := io.ReadFull(r, make([]byte, 1024)); err != nil {
		return err
	}
	close(c.reached)
	<-ctx.Done()
	return ctx.Err()
}

func (c *jobCacher) IsCached(string) bool                { return true }
func (c *jobCacher) Uncache(string) error                { return nil }
func (c *jobCacher) CachedFractions(string) [][2]float64 { return nil }
func (c *jobCacher) Prefetch(context.Context, string, int64, int64) error {
	return nil
}

// noUseCacher is a Cacher that knows caching does nothing useful for it.
type noUseCacher struct{ *jobCacher }

func (noUseCacher) CanCache() bool { return false }

// vaultUnlocker opens every vault as the Source it was given.
type vaultUnlocker struct {
	*fake
	vault source.Source
}

func (u *vaultUnlocker) Unlock(context.Context, string, string) (source.Source, error) {
	return u.vault, nil
}

func cacheManager(t *testing.T) (*source.Manager, chan source.Event) {
	t.Helper()
	events := make(chan source.Event, 16)
	m, err := source.NewManager(t.TempDir(), newMemHost(), func(e source.Event) {
		if e.Kind == "cache" {
			events <- e
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	return m, events
}

func awaitReached(t *testing.T, c *jobCacher) {
	t.Helper()
	select {
	case <-c.reached:
	case <-time.After(5 * time.Second):
		t.Fatal("the cache job never started reading")
	}
}

func awaitEvent(t *testing.T, events chan source.Event) source.Event {
	t.Helper()
	select {
	case e := <-events:
		return e
	case <-time.After(5 * time.Second):
		t.Fatal("no cache event")
	}
	return source.Event{}
}

func TestCacheJobProgressAndCancel(t *testing.T) {
	m, events := cacheManager(t)
	c := newJobCacher(t)
	sid := addSource(t, m, c)
	job, err := m.StartCache(context.Background(), sid, "a.bin")
	if err != nil {
		t.Fatal(err)
	}
	awaitReached(t, c)
	done, total, _, ok := m.CacheProgress(job)
	if !ok || done != 1024 || total != 4096 {
		t.Errorf("progress = %d of %d, %v", done, total, ok)
	}
	m.CancelCache(job)
	e := awaitEvent(t, events)
	if e.Job != job || e.SourceID != sid || !strings.HasPrefix(e.Message, errcode.Cancelled+":") {
		t.Errorf("event = %+v", e)
	}
	if _, _, _, ok := m.CacheProgress(job); ok {
		t.Error("a finished job should be gone")
	}
}

func TestRemoveCancelsCacheJob(t *testing.T) {
	m, events := cacheManager(t)
	c := newJobCacher(t)
	sid := addSource(t, m, c)
	job, err := m.StartCache(context.Background(), sid, "a.bin")
	if err != nil {
		t.Fatal(err)
	}
	awaitReached(t, c)
	if err := m.Remove(context.Background(), sid); err != nil {
		t.Fatal(err)
	}
	if _, _, _, ok := m.CacheProgress(job); ok {
		t.Error("Remove should have ended the job")
	}
	if e := awaitEvent(t, events); !strings.HasPrefix(e.Message, errcode.Cancelled+":") {
		t.Errorf("event = %+v", e)
	}
	if _, err := m.StartCache(context.Background(), sid, "a.bin"); err == nil {
		t.Error("StartCache on a removed source should fail")
	}
}

func TestLockCancelsCacheJob(t *testing.T) {
	m, events := cacheManager(t)
	c := newJobCacher(t)
	sid := addSource(t, m, &vaultUnlocker{fake: newFake(), vault: c})
	vid, err := m.UnlockVault(context.Background(), sid, "v", "pw", false)
	if err != nil {
		t.Fatal(err)
	}
	job, err := m.StartCache(context.Background(), vid, "a.bin")
	if err != nil {
		t.Fatal(err)
	}
	awaitReached(t, c)
	if err := m.LockVault(vid); err != nil {
		t.Fatal(err)
	}
	if _, _, _, ok := m.CacheProgress(job); ok {
		t.Error("LockVault should have ended the job")
	}
	if e := awaitEvent(t, events); e.SourceID != vid {
		t.Errorf("event = %+v", e)
	}
}

func TestStartCacheOnSourceWithoutCacher(t *testing.T) {
	m, _ := cacheManager(t)
	sid := addSource(t, m, newFake())
	if _, err := m.StartCache(context.Background(), sid, "a.bin"); !errors.Is(err, errors.ErrUnsupported) {
		t.Errorf("err = %v", err)
	}
}

func TestCanCache(t *testing.T) {
	m, _ := cacheManager(t)
	ctx := context.Background()
	for _, tc := range []struct {
		name string
		src  source.Source
		want bool
	}{
		{"no Cacher", newFake(), false},
		{"Cacher", newJobCacher(t), true},
		{"Cacher that cannot help", noUseCacher{newJobCacher(t)}, false},
	} {
		got, err := m.CanCache(ctx, addSource(t, m, tc.src))
		if err != nil || got != tc.want {
			t.Errorf("%s: CanCache = %v, %v, want %v", tc.name, got, err, tc.want)
		}
	}
	if _, err := m.CanCache(ctx, "nope"); err == nil {
		t.Error("an unknown source should be an error")
	}
}

func TestVaultOnLocalFolderCannotCache(t *testing.T) {
	_, _, v := newVault(t)
	cs, ok := v.(source.CacheSupport)
	if !ok || cs.CanCache() {
		t.Errorf("CacheSupport = %v, want a vault on a local folder to report false", ok)
	}
}

func TestOpenReturnsTheConnectError(t *testing.T) {
	m, _ := cacheManager(t)
	_, err := m.Open(context.Background(), "nope")
	if err == nil || !strings.Contains(err.Error(), "no source nope") {
		t.Errorf("err = %v", err)
	}
}
