package insta360

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeLink records writes and serves a battery level. Writes are joined back
// into frames so tests compare whole frames, not 20-byte chunks.
type fakeLink struct {
	mu      sync.Mutex
	calls   int
	writes  [][]byte // whole frames
	partial []byte
	battery []byte
	closed  bool
	onWrite func(frame []byte)
}

func (l *fakeLink) Write(char string, data []byte) error {
	l.mu.Lock()
	l.calls++
	if char != Spec().Write {
		l.mu.Unlock()
		return errors.New("wrong characteristic " + char)
	}
	l.partial = append(l.partial, data...)
	var done []byte
	if len(l.partial) >= 4 {
		n := int(l.partial[0]) | int(l.partial[1])<<8
		if len(l.partial) >= n {
			done = l.partial[:n]
			l.writes = append(l.writes, done)
			l.partial = l.partial[n:]
		}
	}
	cb := l.onWrite
	l.mu.Unlock()
	if done != nil && cb != nil {
		cb(done)
	}
	return nil
}

func (l *fakeLink) Read(char string) ([]byte, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.calls++
	if char != Spec().BatteryLevel || l.battery == nil {
		return nil, errors.New("not readable")
	}
	return l.battery, nil
}

func (l *fakeLink) Close() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.calls++
	l.closed = true
	return nil
}

func (l *fakeLink) frames() [][]byte {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([][]byte(nil), l.writes...)
}

// messages are the written frames that are not keep-alives.
func (l *fakeLink) messages() [][]byte {
	var out [][]byte
	for _, f := range l.frames() {
		if !bytes.Equal(f, EncodeKeepAlive()) {
			out = append(out, f)
		}
	}
	return out
}

// fastBLE shortens the session's timings so tests run in milliseconds.
func fastBLE(l Link, onNote func(Frame), log func(string)) *BLE {
	b := NewBLE(l, onNote, log)
	b.keepAliveEvery = 20 * time.Millisecond
	b.timeout = 100 * time.Millisecond
	b.silentAfter = 150 * time.Millisecond
	return b
}

// reply delivers a frame to the session as the camera would, in chunks.
func reply(b *BLE, frame []byte) {
	for _, c := range Chunks(frame) {
		b.Deliver(Spec().Notify, c)
	}
}

func okReply(seq uint32, body ...byte) []byte {
	f, _ := EncodeMessage(CaptureStatus, seq, body)
	f[7], f[8] = byte(StatusOK), 0 // code -> 200
	return f
}

func TestStartSendsSyncThenKeepAlive(t *testing.T) {
	l := &fakeLink{}
	b := fastBLE(l, nil, nil)
	if err := b.Start(); err != nil {
		t.Fatal(err)
	}
	defer b.Detached(nil)
	time.Sleep(55 * time.Millisecond)
	fs := l.frames()
	if len(fs) < 3 || !bytes.Equal(fs[0], EncodeSync()) {
		t.Fatalf("writes %x", fs)
	}
	for _, f := range fs[1:] {
		if !bytes.Equal(f, EncodeKeepAlive()) {
			t.Errorf("unexpected write %x", f)
		}
	}
}

func TestDoMatchesReplyBySeq(t *testing.T) {
	l := &fakeLink{}
	b := fastBLE(l, nil, nil)
	b.timeout = 2 * time.Second
	type res struct {
		f   Frame
		err error
	}
	out := make([]chan res, 2)
	for i := range out {
		out[i] = make(chan res, 1)
		go func(i int) {
			f, err := b.Do(context.Background(), CaptureStatus, nil)
			out[i] <- res{f, err}
		}(i)
		for len(l.messages()) < i+1 {
			time.Sleep(time.Millisecond)
		}
	}
	reply(b, okReply(2, 0x08, 0x02))
	reply(b, okReply(1, 0x08, 0x01))
	for i, want := range []byte{1, 2} {
		r := <-out[i]
		if r.err != nil || r.f.Seq != uint32(i+1) || r.f.Body[1] != want {
			t.Errorf("caller %d got %+v, %v", i, r.f, r.err)
		}
	}
}

func TestNotificationDoesNotCompleteRequest(t *testing.T) {
	l := &fakeLink{}
	var notes []Frame
	var mu sync.Mutex
	b := fastBLE(l, func(f Frame) { mu.Lock(); notes = append(notes, f); mu.Unlock() }, nil)
	b.timeout = 300 * time.Millisecond
	done := make(chan error, 1)
	go func() { _, err := b.Do(context.Background(), CaptureStatus, nil); done <- err }()
	for len(l.messages()) < 1 {
		time.Sleep(time.Millisecond)
	}
	// A camera notification (flag 0xF4) that happens to carry seq 1.
	reply(b, mustHex(t, "16000000040000102002010000f40000081810003800"))
	select {
	case err := <-done:
		t.Fatalf("request completed by a notification: %v", err)
	case <-time.After(50 * time.Millisecond):
	}
	mu.Lock()
	if len(notes) != 1 || notes[0].Code != NoteCaptureStatus {
		t.Errorf("notes %+v", notes)
	}
	mu.Unlock()
	reply(b, okReply(1))
	if err := <-done; err != nil {
		t.Errorf("Do: %v", err)
	}
}

func TestTimeoutDoesNotResend(t *testing.T) {
	l := &fakeLink{}
	b := fastBLE(l, nil, nil)
	_, err := b.Do(context.Background(), StartCapture, nil)
	if !errors.Is(err, ErrTimeout) {
		t.Fatalf("err %v, want ErrTimeout", err)
	}
	time.Sleep(50 * time.Millisecond)
	if n := len(l.messages()); n != 1 {
		t.Errorf("%d message frames written, want 1", n)
	}
}

func TestDetachFailsPending(t *testing.T) {
	l := &fakeLink{}
	b := fastBLE(l, nil, nil)
	b.timeout = 5 * time.Second
	if err := b.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { _, err := b.Do(context.Background(), CaptureStatus, nil); done <- err }()
	for len(l.messages()) < 2 {
		time.Sleep(time.Millisecond)
	}
	b.Detached(errors.New("gone"))
	select {
	case err := <-done:
		if !errors.Is(err, ErrUnreachable) {
			t.Errorf("err %v, want ErrUnreachable", err)
		}
	case <-time.After(time.Second):
		t.Fatal("pending request not failed")
	}
	n := len(l.frames())
	time.Sleep(60 * time.Millisecond)
	if len(l.frames()) != n {
		t.Error("keep-alives continued after detach")
	}
	reply(b, okReply(1)) // a late reply is dropped
	if _, err := b.Do(context.Background(), CaptureStatus, nil); !errors.Is(err, ErrUnreachable) {
		t.Errorf("Do after detach: %v", err)
	}
}

func TestSilentCameraDetaches(t *testing.T) {
	l := &fakeLink{}
	b := fastBLE(l, nil, nil)
	b.timeout = 5 * time.Second
	if err := b.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { _, err := b.Do(context.Background(), CaptureStatus, nil); done <- err }()
	select {
	case err := <-done:
		if !errors.Is(err, ErrUnreachable) {
			t.Errorf("err %v, want ErrUnreachable", err)
		}
	case <-time.After(time.Second):
		t.Fatal("silent camera not detached")
	}
	l.mu.Lock()
	closed := l.closed
	l.mu.Unlock()
	if !closed {
		t.Error("link not closed")
	}
}

func TestRejected(t *testing.T) {
	l := &fakeLink{}
	b := fastBLE(l, nil, nil)
	b.timeout = time.Second
	l.onWrite = func(f []byte) {
		r := okReply(uint32(f[10]))
		r[7], r[8] = 0x90, 0x01 // 400
		go reply(b, r)
	}
	_, err := b.Do(context.Background(), CaptureStatus, nil)
	if !errors.Is(err, ErrRejected) || !strings.Contains(err.Error(), "400") {
		t.Errorf("err %v", err)
	}
}

func TestUnknownFrameLoggedByLength(t *testing.T) {
	var logs []string
	b := fastBLE(&fakeLink{}, nil, func(s string) { logs = append(logs, s) })
	reply(b, mustHex(t, "0a000000090000010201"))
	if len(logs) != 1 || logs[0] != "unknown frame, 10 bytes" {
		t.Errorf("logs %q", logs)
	}
}

func TestBattery(t *testing.T) {
	b := fastBLE(&fakeLink{battery: []byte{57}}, nil, nil)
	if v, err := b.Battery(); err != nil || v != 57 {
		t.Errorf("Battery() = %d, %v", v, err)
	}
	if _, err := fastBLE(&fakeLink{}, nil, nil).Battery(); err == nil {
		t.Error("Battery() without the characteristic did not fail")
	}
}

// replay plays a recording: written frames ('>') are checked against what the
// session writes, received frames ('<') are delivered to it.
func replay(t *testing.T, name string, firstSeq uint32, run func(b *BLE)) {
	t.Helper()
	f, err := os.Open(name)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	// groups[k] are the frames received after the k-th write, up to the next.
	var want [][]byte
	var groups [][][]byte
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := sc.Text()
		switch {
		case strings.HasPrefix(line, "> "):
			want = append(want, mustHex(t, line[2:]))
			groups = append(groups, nil)
		case strings.HasPrefix(line, "< ") && len(groups) > 0:
			groups[len(groups)-1] = append(groups[len(groups)-1], mustHex(t, line[2:]))
		}
	}
	l := &fakeLink{}
	b := fastBLE(l, nil, nil)
	b.timeout = 2 * time.Second
	b.seq = firstSeq - 1
	var mu sync.Mutex
	k := 0
	l.onWrite = func(frame []byte) {
		if bytes.Equal(frame, EncodeKeepAlive()) {
			return
		}
		mu.Lock()
		var g [][]byte
		if k < len(groups) {
			g = groups[k]
		}
		k++
		mu.Unlock()
		go func() {
			for _, r := range g {
				reply(b, r)
			}
		}()
	}
	run(b)
	got := l.messages()
	if len(got) != len(want) {
		t.Fatalf("%s: wrote %d frames, recording has %d: %x", name, len(got), len(want), got)
	}
	for k := range want {
		if !bytes.Equal(got[k], want[k]) {
			t.Errorf("%s: write %d = %x, recorded %x", name, k, got[k], want[k])
		}
	}
}

func TestReplayRecordedStatus(t *testing.T) {
	replay(t, "testdata/ble/status.hex", 1, func(b *BLE) {
		if err := b.Start(); err != nil {
			t.Fatal(err)
		}
		defer b.Detached(nil)
		f, err := b.Do(context.Background(), CaptureStatus, nil)
		if err != nil {
			t.Fatal(err)
		}
		if _, v, ok := Field(f.Body, 1, 1); !ok || v != 0 {
			t.Errorf("idle status field 1.1 = %d, %v", v, ok)
		}
	})
}

func TestReplayRecordedRecording(t *testing.T) {
	replay(t, "testdata/ble/record.hex", 3, func(b *BLE) {
		if _, err := b.Do(context.Background(), StartCapture, nil); err != nil {
			t.Fatal(err)
		}
		f, err := b.Do(context.Background(), StopCapture, nil)
		if err != nil {
			t.Fatal(err)
		}
		if p, _, ok := Field(f.Body, 1, 1); !ok || !strings.HasSuffix(string(p), ".insv") {
			t.Errorf("stop path %q", p)
		}
		if _, err := b.Do(context.Background(), CaptureStatus, nil); err != nil {
			t.Fatal(err)
		}
	})
}

// A detach between a command being queued and written stops the write, so
// the camera never acts on a command reported as failed.
func TestDetachBeforeSendWritesNothing(t *testing.T) {
	l := &fakeLink{}
	b := fastBLE(l, nil, nil)
	b.beforeSend = func() { b.Detached(nil) }
	if _, err := b.Do(context.Background(), StartCapture, nil); !errors.Is(err, ErrUnreachable) {
		t.Errorf("Do: %v, want ErrUnreachable", err)
	}
	if n := len(l.messages()); n != 0 {
		t.Errorf("%d command frames written after detach", n)
	}
}
