package cache

import (
	"bytes"
	"context"
	"testing"
	"time"
)

func recv(t *testing.T, ch <-chan string, want string) {
	t.Helper()
	select {
	case got := <-ch:
		if got != want {
			t.Fatalf("got %q, want %q", got, want)
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out waiting for %q", want)
	}
}

// slowFetch reports each start on events and blocks until released or cancelled.
func slowFetch(name string, events chan<- string, release <-chan struct{}) Fetch {
	return func(ctx context.Context, off, n int64) ([]byte, error) {
		events <- name + " starts"
		select {
		case <-release:
			return bytes.Repeat([]byte{1}, int(n)), nil
		case <-ctx.Done():
			events <- name + " cancelled"
			return nil, ctx.Err()
		}
	}
}

func TestFocusedFileGoesFirst(t *testing.T) {
	r, err := NewRanges(t.TempDir(), 0)
	if err != nil {
		t.Fatal(err)
	}
	th := NewThrough(r)
	defer SetFocus("")
	SetFocus("")
	size := int64(1 << 20)
	events, done := make(chan string, 10), make(chan string, 10)
	releaseBack, releaseFront := make(chan struct{}), make(chan struct{})
	read := func(key string, f Fetch) {
		if n, err := th.ReadAt(Meta{key, "v", size}, 0, make([]byte, 10), f); err != nil || n != 10 {
			t.Errorf("%s: %d, %v", key, n, err)
		}
		done <- key
	}

	go read("back", slowFetch("back", events, releaseBack))
	recv(t, events, "back starts")
	SetFocus("front")
	go read("front", slowFetch("front", events, releaseFront))
	// The two events come from different goroutines.
	got := map[string]bool{<-events: true, <-events: true}
	if !got["back cancelled"] || !got["front starts"] {
		t.Fatalf("got %v", got)
	}
	// A small sidecar is not held back.
	if _, err := th.ReadAt(Meta{"sidecar", "v", 10}, 0, make([]byte, 10), func(context.Context, int64, int64) ([]byte, error) {
		return make([]byte, 10), nil
	}); err != nil {
		t.Fatal(err)
	}
	select {
	case e := <-events:
		t.Fatalf("%q while the focused file was being fetched", e)
	case <-time.After(2 * focusGrace):
	}
	close(releaseFront)
	recv(t, done, "front")
	recv(t, events, "back starts")
	close(releaseBack)
	recv(t, done, "back")
}

func TestPlayerTakesOverAWindowBeingFilledAhead(t *testing.T) {
	r, _ := NewRanges(t.TempDir(), 0)
	th := NewThrough(r)
	defer SetFocus("")
	SetFocus("video")
	m := Meta{"video", "v", WholeFileMax + 2*Window}
	events, done := make(chan string, 10), make(chan string, 10)
	release, other := make(chan struct{}), make(chan struct{})
	go func() {
		if err := th.Fill(m, 0, slowFetch("ahead", events, release)); err != nil {
			t.Error(err)
		}
		done <- "ahead"
	}()
	recv(t, events, "ahead starts")
	go func() {
		// The same window: it waits for the fetch under way.
		if _, err := th.ReadAt(m, 5, make([]byte, 10), slowFetch("player", events, release)); err != nil {
			t.Error(err)
		}
		done <- "player"
	}()
	time.Sleep(50 * time.Millisecond)
	go func() {
		// Another window of the player's: it must not cancel the first now.
		th.ReadAt(m, Window, make([]byte, 10), slowFetch("next", events, other))
		done <- "next"
	}()
	recv(t, events, "next starts")
	close(release)
	got := map[string]bool{<-done: true, <-done: true}
	if !got["ahead"] || !got["player"] {
		t.Fatalf("got %v", got)
	}
	close(other)
	recv(t, done, "next")
}

func TestChangingFocusReleasesTheOldFile(t *testing.T) {
	th := NewThrough(nil)
	defer SetFocus("")
	SetFocus("old")
	events := make(chan string, 10)
	release := make(chan struct{})
	for _, k := range []string{"old", "new"} {
		go th.ReadAt(Meta{k, "v", 1 << 20}, 0, make([]byte, 1), slowFetch(k, events, release))
		if k == "old" {
			recv(t, events, "old starts")
			SetFocus("new")
		}
	}
	got := map[string]bool{<-events: true, <-events: true}
	if !got["old cancelled"] || !got["new starts"] {
		t.Fatalf("got %v", got)
	}
	close(release)
	recv(t, events, "old starts")
}

func TestOnlyAFewFetchesRunAtOnceButTheFocusedOneAlways(t *testing.T) {
	th := NewThrough(nil)
	defer SetFocus("")
	SetFocus("")
	events := make(chan string, 100)
	release := make(chan struct{})
	const all = 10
	done := make(chan string, all+1)
	read := func(k string, rel <-chan struct{}) {
		if _, err := th.ReadAt(Meta{k, "v", 1 << 20}, 0, make([]byte, 1), slowFetch(k, events, rel)); err != nil {
			t.Error(err)
		}
		done <- k
	}
	for i := range all {
		go read(string(rune('a'+i)), release)
	}
	started := func(want int) {
		t.Helper()
		for range want {
			select {
			case <-events:
			case <-time.After(5 * time.Second):
				t.Fatal("too few fetches started")
			}
		}
		select {
		case e := <-events:
			t.Fatalf("one too many: %s", e)
		case <-time.After(100 * time.Millisecond):
		}
	}
	started(slots)
	release <- struct{}{} // one ends, one more starts
	started(1)
	close(release)
	for range all {
		<-done
	}
}
