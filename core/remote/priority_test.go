package remote

import (
	"bytes"
	"context"
	"fmt"
	"net/http"
	"sync"
	"testing"
	"time"

	"github.com/adrianm/imagethat/core/cache"
)

// slowLink shares one rate among all responses, as a home connection does.
type slowLink struct {
	http.ResponseWriter
	ctx  context.Context
	link *sync.Mutex
}

const linkRate = 8 << 20 // bytes a second

func (s slowLink) Write(p []byte) (int, error) {
	total := 0
	for len(p) > 0 {
		if err := s.ctx.Err(); err != nil {
			return total, err
		}
		n := min(len(p), 32<<10)
		s.link.Lock()
		time.Sleep(time.Duration(n) * time.Second / linkRate)
		s.link.Unlock()
		k, err := s.ResponseWriter.Write(p[:n])
		total += k
		if err != nil {
			return total, err
		}
		p = p[n:]
	}
	return total, nil
}

func TestViewedFileBeatsBackgroundDownloadsOnASlowLink(t *testing.T) {
	const size, others = 2 << 20, 8
	viewed := pattern(9, size)
	remote, local, fake, _ := setup(t, viewed)
	for i := range others {
		if _, err := local.Create(fmt.Sprintf("back%d.jpg", i), bytes.NewReader(pattern(byte(i), size))); err != nil {
			t.Fatal(err)
		}
	}
	var link sync.Mutex
	fake.wrap = func(w http.ResponseWriter, r *http.Request) http.ResponseWriter {
		return slowLink{w, r.Context(), &link}
	}
	defer cache.SetFocus("")

	var wg sync.WaitGroup
	for i := range others {
		wg.Add(1)
		go func() {
			defer wg.Done()
			got, err := remote.ReadFile(fmt.Sprintf("back%d.jpg", i))
			if err != nil || !bytes.Equal(got, pattern(byte(i), size)) {
				t.Errorf("background file %d: %d bytes, %v", i, len(got), err)
			}
		}()
	}
	time.Sleep(100 * time.Millisecond) // they are under way
	start := time.Now()
	if ok, err := remote.Focus("clip.mov"); !ok || err != nil {
		t.Fatal(ok, err)
	}
	got, err := remote.ReadFile("clip.mov")
	took := time.Since(start)
	if err != nil || !bytes.Equal(got, viewed) {
		t.Fatalf("viewed file: %d bytes, %v", len(got), err)
	}
	wg.Wait()
	all := time.Since(start)
	t.Logf("viewed file after %v, everything after %v", took, all)
	if took > all/3 {
		t.Errorf("the viewed file took %v of %v: it did not go first", took, all)
	}
}
