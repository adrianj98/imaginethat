package insta360

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"time"
)

var (
	// ErrTimeout means the camera did not answer a command in time. The
	// command is never sent again by this package.
	ErrTimeout = errors.New("insta360: no reply from the camera")
	// ErrUnreachable means the Bluetooth link is gone.
	ErrUnreachable = errors.New("insta360: camera not reachable")
	// ErrRejected means the camera answered with a status other than 200.
	ErrRejected = errors.New("insta360: camera rejected the command")
)

// BLE is one Bluetooth session with a camera.
type BLE struct {
	link   Link
	onNote func(Frame)
	log    func(string)

	keepAliveEvery time.Duration
	timeout        time.Duration
	silentAfter    time.Duration

	writeMu sync.Mutex // one frame on the air at a time

	mu       sync.Mutex
	seq      uint32
	pending  map[uint32]chan Frame
	re       Reassembler
	lastSeen time.Time
	stop     chan struct{} // closed on detach
	detached bool

	// onDetach, if set, is called once, on its own goroutine, when the
	// session ends for any reason (a dropped link or a silent camera).
	onDetach func()
	// beforeSend is a test hook run between queuing a command and writing it.
	beforeSend func()
}

// NewBLE makes a session over l. onNote receives camera notifications and
// log receives diagnostics; either may be nil.
func NewBLE(l Link, onNote func(Frame), log func(string)) *BLE {
	if onNote == nil {
		onNote = func(Frame) {}
	}
	if log == nil {
		log = func(string) {}
	}
	return &BLE{
		link: l, onNote: onNote, log: log,
		keepAliveEvery: 2 * time.Second,
		timeout:        5 * time.Second,
		silentAfter:    10 * time.Second, // the camera sends a keep-alive every second
		pending:        map[uint32]chan Frame{},
		stop:           make(chan struct{}),
	}
}

// Start sends the handshake, then keeps the link alive and watches for a
// camera that has gone silent.
func (b *BLE) Start() error {
	b.mu.Lock()
	b.lastSeen = time.Now()
	b.mu.Unlock()
	if err := b.send(EncodeSync()); err != nil {
		return err
	}
	go b.keepAlive()
	return nil
}

func (b *BLE) keepAlive() {
	t := time.NewTicker(b.keepAliveEvery)
	defer t.Stop()
	for {
		select {
		case <-b.stop:
			return
		case <-t.C:
		}
		b.mu.Lock()
		silent := time.Since(b.lastSeen) > b.silentAfter
		b.mu.Unlock()
		if silent {
			b.log("camera silent, closing the link")
			b.link.Close()
			b.Detached(ErrUnreachable)
			return
		}
		if err := b.send(EncodeKeepAlive()); err != nil {
			b.log("keep-alive write failed: " + err.Error())
		}
	}
}

func (b *BLE) send(frame []byte) error {
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	for _, c := range Chunks(frame) {
		if err := b.link.Write(Spec().Write, c); err != nil {
			return err
		}
	}
	return nil
}

// Deliver takes a notification chunk from the link.
func (b *BLE) Deliver(char string, chunk []byte) {
	if char != Spec().Notify {
		return
	}
	b.mu.Lock()
	if b.detached {
		b.mu.Unlock()
		return
	}
	b.lastSeen = time.Now()
	frames, err := b.re.Push(chunk)
	b.mu.Unlock()
	if err != nil {
		b.log(fmt.Sprintf("dropped a bad frame (%d bytes in the chunk)", len(chunk)))
	}
	for _, f := range frames {
		b.dispatch(f)
	}
}

func (b *BLE) dispatch(f Frame) {
	switch f.Type {
	case typeKeepAlive, typeSync:
		return
	case typeMessage:
	default:
		b.log(fmt.Sprintf("unknown frame, %d bytes", 5+len(f.Body)))
		return
	}
	if f.Flags == flagCommand {
		b.mu.Lock()
		ch, ok := b.pending[f.Seq]
		delete(b.pending, f.Seq)
		b.mu.Unlock()
		if ok {
			ch <- f
			return
		}
	}
	b.onNote(f)
}

// Detached ends the session: pending commands fail with ErrUnreachable and
// nothing more is sent. The app calls it when the link drops.
func (b *BLE) Detached(error) {
	b.mu.Lock()
	if b.detached {
		b.mu.Unlock()
		return
	}
	b.detached = true
	close(b.stop)
	pending := b.pending
	b.pending = map[uint32]chan Frame{}
	onDetach := b.onDetach
	b.mu.Unlock()
	for _, ch := range pending {
		close(ch)
	}
	if onDetach != nil {
		go onDetach()
	}
}

// sendCommand writes a command frame unless the session has ended, checked
// while holding the write lock, so nothing goes out after a detach.
func (b *BLE) sendCommand(frame []byte) error {
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	b.mu.Lock()
	gone := b.detached
	b.mu.Unlock()
	if gone {
		return ErrUnreachable
	}
	for _, c := range Chunks(frame) {
		if err := b.link.Write(Spec().Write, c); err != nil {
			return err
		}
	}
	return nil
}

// Do sends one command and waits for its reply.
func (b *BLE) Do(ctx context.Context, code Code, body []byte) (Frame, error) {
	b.mu.Lock()
	if b.detached {
		b.mu.Unlock()
		return Frame{}, ErrUnreachable
	}
	b.seq = (b.seq + 1) & 0xFFFFFF
	if b.seq == 0 {
		b.seq = 1
	}
	seq := b.seq
	frame, err := EncodeMessage(code, seq, body)
	if err != nil {
		b.mu.Unlock()
		return Frame{}, err
	}
	ch := make(chan Frame, 1)
	b.pending[seq] = ch
	b.mu.Unlock()

	forget := func() {
		b.mu.Lock()
		delete(b.pending, seq)
		b.mu.Unlock()
	}
	if b.beforeSend != nil {
		b.beforeSend()
	}
	if err := b.sendCommand(frame); err != nil {
		forget()
		if errors.Is(err, ErrUnreachable) {
			return Frame{}, err
		}
		return Frame{}, fmt.Errorf("%w: %v", ErrUnreachable, err)
	}
	t := time.NewTimer(b.timeout)
	defer t.Stop()
	select {
	case f, ok := <-ch:
		if !ok {
			return Frame{}, ErrUnreachable
		}
		if f.Code != StatusOK {
			return f, fmt.Errorf("%w: status %d", ErrRejected, f.Code)
		}
		return f, nil
	case <-t.C:
		forget()
		return Frame{}, ErrTimeout
	case <-ctx.Done():
		forget()
		return Frame{}, ctx.Err()
	}
}

// Battery reads the standard battery level, 0 to 100. Not every platform
// exposes the battery service (macOS does not).
func (b *BLE) Battery() (int, error) {
	v, err := b.link.Read(Spec().BatteryLevel)
	if err != nil {
		return -1, err
	}
	if len(v) == 0 || v[0] > 100 {
		return -1, fmt.Errorf("insta360: battery level of %d bytes", len(v))
	}
	return int(v[0]), nil
}
