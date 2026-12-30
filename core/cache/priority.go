package cache

import (
	"context"
	"sync"
	"time"
)

// The file on screen comes first. Every network transport's file reads go
// through Through, so this one scheduler sees them all: while the focused
// file is being fetched, other fetches wait, and those already running are
// cancelled and start over afterwards. Of the others only a few run at a time,
// oldest first, so a grid of thumbnails doesn't split the link thirty ways.

// slots is how many fetches run at once, besides those of the focused file.
const slots = 3

// focusGrace is how long other fetches keep waiting after one for the focused
// file ends: a player asks for its next window a moment later.
const focusGrace = 300 * time.Millisecond

// smallFile is the size up to which a file is never held back: photo edits,
// tags and other sidecars the viewer itself waits for.
const smallFile = 256 << 10

// fetchTask is one window being fetched, or waiting to be.
type fetchTask struct {
	key string
	// ahead marks filling the cache ahead of the player. It yields to the
	// player even though it is for the same file.
	ahead bool

	seq       uint64
	first     bool // fetched ahead of everything else
	cancel    context.CancelFunc
	preempted bool
}

type scheduler struct {
	mu        sync.Mutex
	cond      *sync.Cond
	focus     string
	seq       uint64
	lastFirst time.Time
	tasks     map[*fetchTask]struct{}
}

func newScheduler() *scheduler {
	s := &scheduler{tasks: make(map[*fetchTask]struct{})}
	s.cond = sync.NewCond(&s.mu)
	return s
}

// network is shared by every transport: they share one connection.
var network = newScheduler()

// SetFocus names the file on screen by its Meta.Key; "" for none.
func SetFocus(key string) { network.setFocus(key) }

func (s *scheduler) setFocus(key string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.focus == key {
		return
	}
	s.focus = key
	// Leave room for the new file's first fetch.
	s.lastFirst = time.Now()
	for t := range s.tasks {
		t.first = false
	}
	if key != "" {
		for t := range s.tasks {
			if t.key == key && !t.ahead {
				s.putFirstLocked(t)
			}
		}
	}
	s.cond.Broadcast()
}

// putFirstLocked lets t go ahead of everything else, cancelling what runs.
func (s *scheduler) putFirstLocked(t *fetchTask) {
	t.first = true
	for o := range s.tasks {
		if !o.first && o.cancel != nil {
			o.preempted = true
			o.cancel()
		}
	}
	s.cond.Broadcast()
}

// want is called by a reader that needs the window t is fetching.
func (s *scheduler) want(t *fetchTask, ahead bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !ahead && !t.first && s.focus != "" && t.key == s.focus {
		s.putFirstLocked(t)
	}
}

// waitLocked reports whether t has to wait, after having waited a while.
func (s *scheduler) waitLocked(t *fetchTask) bool {
	if t.first {
		return false
	}
	running := 0
	for o := range s.tasks {
		if o == t {
			continue
		}
		if o.cancel != nil && !o.first {
			running++
		}
		// The focused file is being fetched, or an older one is waiting.
		if o.first || (o.cancel == nil && o.seq < t.seq) {
			s.cond.Wait()
			return true
		}
	}
	if running >= slots {
		s.cond.Wait()
		return true
	}
	if s.focus == "" {
		return false
	}
	left := focusGrace - time.Since(s.lastFirst)
	if left <= 0 {
		return false
	}
	timer := time.AfterFunc(left, func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		s.cond.Broadcast()
	})
	s.cond.Wait()
	timer.Stop()
	return true
}

// run fetches t's window when it is its turn.
func (s *scheduler) run(t *fetchTask, fetch func(context.Context) ([]byte, error)) ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.seq++
	t.seq = s.seq
	s.tasks[t] = struct{}{}
	defer func() {
		delete(s.tasks, t)
		s.cond.Broadcast()
	}()
	if !t.ahead && s.focus != "" && t.key == s.focus {
		s.putFirstLocked(t)
	}
	for {
		for s.waitLocked(t) {
		}
		ctx, cancel := context.WithCancel(context.Background())
		t.cancel, t.preempted = cancel, false
		s.cond.Broadcast() // the next in line may have a slot too
		s.mu.Unlock()
		data, err := fetch(ctx)
		cancel()
		s.mu.Lock()
		t.cancel = nil
		if t.first {
			s.lastFirst = time.Now()
		}
		if err != nil && t.preempted {
			continue
		}
		return data, err
	}
}
