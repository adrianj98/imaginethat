package insta360

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sync"
	"time"
)

var (
	// ErrBluetoothOff means Bluetooth control is switched off in the app.
	ErrBluetoothOff = errors.New("insta360: Bluetooth control is off")
	// ErrNoRoute means neither link can carry the control right now.
	ErrNoRoute = errors.New("insta360: camera not connected")
	// ErrWiFiNotJoined means the control needs the camera's Wi-Fi.
	ErrWiFiNotJoined = errors.New("insta360: join the camera's Wi-Fi")
	// ErrNotFound means no camera has that ID.
	ErrNotFound = errors.New("insta360: no such camera")
)

// Status is one camera as the app shows it. Battery and FreeBytes are -1
// when unknown.
type Status struct {
	ID             string    `json:"id"`
	Name           string    `json:"name"`
	Bluetooth      bool      `json:"bluetooth"`
	WiFi           bool      `json:"wifi"`
	Recording      bool      `json:"recording"`
	RecordingSince time.Time `json:"recordingSince"`
	Battery        int       `json:"battery"`
	FreeBytes      int64     `json:"freeBytes"`
	LastFile       string    `json:"lastFile"`
	Error          string    `json:"error"`
}

// Setting is one camera option the app can change.
type Setting struct {
	Key       string   `json:"key"`
	Label     string   `json:"label"`
	Value     string   `json:"value"`
	Choices   []string `json:"choices"`
	NeedsWiFi bool     `json:"needsWiFi"`
}

// settable are the options offered, by OSC name. Set refuses anything else.
var settable = []struct{ key, label string }{
	{"captureMode", "Mode"},
}

// Event tells the app something changed. Kind is "status".
type Event struct {
	Kind string `json:"kind"`
	ID   string `json:"id"`
}

// Options configures Cameras.
type Options struct {
	Bluetooth bool        // Bluetooth control on; when off no Link is ever used
	OSCBase   string      // DefaultOSCBase if empty
	Emit      func(Event) // may be nil
	Log       func(string)
}

type camera struct {
	st         Status
	recVersion int // bumped on every recording change
	link       Link
	ble        *BLE
	detachedAt time.Time
	stopBatt   chan struct{}
}

// Cameras is every camera the app knows, and how each control reaches it.
// Shutter and recording state go over Bluetooth; photo, settings, free space
// and preview over the camera's Wi-Fi (OSC). It is safe for concurrent use.
type Cameras struct {
	osc  *OSC
	emit func(Event)
	log  func(string)

	newBLE      func(Link, func(Frame), func(string)) *BLE
	goneAfter   time.Duration
	batteryEach time.Duration

	mu        sync.Mutex
	bluetooth bool
	cams      map[string]*camera
	preview   context.CancelFunc
	frame     []byte
}

// New makes the camera list.
func New(o Options) *Cameras {
	if o.OSCBase == "" {
		o.OSCBase = DefaultOSCBase
	}
	if o.Emit == nil {
		o.Emit = func(Event) {}
	}
	if o.Log == nil {
		o.Log = func(string) {}
	}
	return &Cameras{
		osc: NewOSC(o.OSCBase), emit: o.Emit, log: o.Log,
		newBLE: NewBLE, goneAfter: 30 * time.Second, batteryEach: time.Minute,
		bluetooth: o.Bluetooth, cams: map[string]*camera{},
	}
}

func (c *Cameras) changed(id string) { c.emit(Event{Kind: "status", ID: id}) }

// Attach starts controlling a camera the app has connected to over
// Bluetooth. The ID is the camera's name, so a camera seen again gets the
// same ID.
func (c *Cameras) Attach(name string, l Link) (string, error) {
	c.mu.Lock()
	if !c.bluetooth {
		c.mu.Unlock()
		return "", ErrBluetoothOff
	}
	id := name
	cam := c.cams[id]
	if cam == nil {
		cam = &camera{st: Status{ID: id, Name: name, Battery: -1, FreeBytes: -1}}
		c.cams[id] = cam
	} else if cam.ble != nil {
		cam.ble.Detached(nil)
		if cam.stopBatt != nil {
			close(cam.stopBatt)
		}
	}
	cam.link = l
	cam.ble = c.newBLE(l, func(f Frame) { c.note(id, f) }, c.log)
	cam.st.Bluetooth, cam.st.Error, cam.detachedAt = true, "", time.Time{}
	cam.stopBatt = make(chan struct{})
	b, stop := cam.ble, cam.stopBatt
	c.mu.Unlock()

	if err := b.Start(); err != nil {
		c.Detached(id, err)
		return "", fmt.Errorf("%w: %v", ErrUnreachable, err)
	}
	c.changed(id)
	go c.afterAttach(id, b, stop, c.recVersion(id))
	return id, nil
}

// afterAttach reads the recording state once, then the battery now and
// every batteryEach.
// before is the recording version at attach, taken before this goroutine
// runs, so a start that races ahead of the query is never undone.
func (c *Cameras) afterAttach(id string, b *BLE, stop chan struct{}, before int) {
	if f, err := b.Do(context.Background(), CaptureStatus, nil); err == nil {
		_, v, ok := Field(f.Body, 1, 1)
		// A start, stop or notification while the query was out is newer.
		if c.recVersion(id) == before {
			c.setRecording(id, ok && v != 0)
		}
	}
	t := time.NewTicker(c.batteryEach)
	defer t.Stop()
	for {
		if v, err := b.Battery(); err == nil {
			c.update(id, func(s *Status) { s.Battery = v })
		}
		select {
		case <-stop:
			return
		case <-t.C:
		}
	}
}

func (c *Cameras) update(id string, f func(*Status)) {
	c.mu.Lock()
	cam := c.cams[id]
	if cam != nil {
		f(&cam.st)
	}
	c.mu.Unlock()
	if cam != nil {
		c.changed(id)
	}
}

func (c *Cameras) recVersion(id string) int {
	c.mu.Lock()
	defer c.mu.Unlock()
	if cam := c.cams[id]; cam != nil {
		return cam.recVersion
	}
	return 0
}

func (c *Cameras) setRecording(id string, on bool) {
	c.mu.Lock()
	if cam := c.cams[id]; cam != nil {
		cam.recVersion++
	}
	c.mu.Unlock()
	c.update(id, func(s *Status) {
		if on && !s.Recording {
			s.RecordingSince = time.Now()
		}
		if !on {
			s.RecordingSince = time.Time{}
		}
		s.Recording = on
	})
}

func (c *Cameras) note(id string, f Frame) {
	if f.Code == NoteCaptureStatus {
		_, v, ok := Field(f.Body, 1)
		c.setRecording(id, ok && v != 0)
	}
}

// Deliver passes a Bluetooth notification chunk to a camera.
func (c *Cameras) Deliver(id, char string, chunk []byte) {
	c.mu.Lock()
	cam := c.cams[id]
	c.mu.Unlock()
	if cam != nil && cam.ble != nil {
		cam.ble.Deliver(char, chunk)
	}
}

// Detached tells the camera list a Bluetooth link dropped.
func (c *Cameras) Detached(id string, err error) {
	c.mu.Lock()
	cam := c.cams[id]
	if cam == nil || cam.ble == nil {
		c.mu.Unlock()
		return
	}
	cam.ble.Detached(err)
	close(cam.stopBatt)
	cam.ble, cam.link, cam.stopBatt = nil, nil, nil
	cam.st.Bluetooth = false
	cam.detachedAt = time.Now()
	c.mu.Unlock()
	c.changed(id)
}

// List returns every camera, dropping those out of reach for goneAfter.
func (c *Cameras) List() []Status {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := []Status{}
	for id, cam := range c.cams {
		if cam.ble == nil && !cam.detachedAt.IsZero() && time.Since(cam.detachedAt) > c.goneAfter {
			delete(c.cams, id)
			continue
		}
		out = append(out, cam.st)
	}
	return out
}

// Status returns one camera.
func (c *Cameras) Status(id string) (Status, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	cam := c.cams[id]
	if cam == nil {
		return Status{}, ErrNotFound
	}
	return cam.st, nil
}

func (c *Cameras) bleOf(id string) *BLE {
	c.mu.Lock()
	defer c.mu.Unlock()
	if cam := c.cams[id]; cam != nil {
		return cam.ble
	}
	return nil
}

// wifi checks the camera's Wi-Fi and records the answer on id.
func (c *Cameras) wifi(ctx context.Context, id string) bool {
	ok := c.osc.Reachable(ctx)
	c.update(id, func(s *Status) { s.WiFi = ok })
	return ok
}

// Shutter takes a photo or starts or stops recording. action is "photo",
// "start" or "stop". A command that times out is not sent again.
func (c *Cameras) Shutter(ctx context.Context, id, action string) error {
	var code Code
	var osc string
	switch action {
	case "photo":
		// The X5 ignores TAKE_PICTURE over Bluetooth (recorded 2026-11-13).
		if !c.wifi(ctx, id) {
			return ErrNoRoute
		}
		return c.osc.Execute(ctx, "camera.takePicture")
	case "start":
		code, osc = StartCapture, "camera.startCapture"
	case "stop":
		code, osc = StopCapture, "camera.stopCapture"
	default:
		return fmt.Errorf("%w: %q", ErrNotAllowed, action)
	}
	if b := c.bleOf(id); b != nil {
		f, err := b.Do(ctx, code, nil)
		if err != nil {
			return err
		}
		c.setRecording(id, code == StartCapture)
		if p, _, ok := Field(f.Body, 1, 1); ok {
			c.update(id, func(s *Status) { s.LastFile = string(p) })
		}
		return nil
	}
	if !c.wifi(ctx, id) {
		return ErrNoRoute
	}
	if err := c.osc.Execute(ctx, osc); err != nil {
		return err
	}
	c.setRecording(id, code == StartCapture)
	return nil
}

// Settings returns the options the app offers. Without the camera's Wi-Fi
// they come back with no value or choices.
func (c *Cameras) Settings(ctx context.Context, id string) ([]Setting, error) {
	out := make([]Setting, len(settable))
	for i, s := range settable {
		out[i] = Setting{Key: s.key, Label: s.label, NeedsWiFi: true}
	}
	if !c.wifi(ctx, id) {
		return out, nil
	}
	names := []string{"batteryLevel", "remainingSpace"}
	for _, s := range settable {
		names = append(names, s.key, s.key+"Support")
	}
	opts, err := c.osc.Options(ctx, names)
	if err != nil {
		return out, err
	}
	for i := range out {
		json.Unmarshal(opts[out[i].Key], &out[i].Value)
		json.Unmarshal(opts[out[i].Key+"Support"], &out[i].Choices)
	}
	var level float64
	var free int64
	hasLevel := json.Unmarshal(opts["batteryLevel"], &level) == nil && opts["batteryLevel"] != nil
	hasFree := json.Unmarshal(opts["remainingSpace"], &free) == nil && opts["remainingSpace"] != nil
	c.update(id, func(s *Status) {
		if hasLevel && s.Battery < 0 || hasLevel && !s.Bluetooth {
			s.Battery = int(level*100 + 0.5)
		}
		if hasFree {
			s.FreeBytes = free
		}
	})
	return out, nil
}

// Set changes one offered option.
func (c *Cameras) Set(ctx context.Context, id, key, value string) error {
	ok := false
	for _, s := range settable {
		ok = ok || s.key == key
	}
	if !ok {
		return fmt.Errorf("%w: setting %q", ErrNotAllowed, key)
	}
	if !c.wifi(ctx, id) {
		return ErrWiFiNotJoined
	}
	return c.osc.SetOption(ctx, key, value)
}

// WiFiOn asks the camera to turn its Wi-Fi on. The X5 sends no reply to
// this, so silence counts as sent.
func (c *Cameras) WiFiOn(ctx context.Context, id string) error {
	b := c.bleOf(id)
	if b == nil {
		return ErrNoRoute
	}
	ctx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	_, err := b.Do(ctx, OpenWiFi, nil)
	if errors.Is(err, ErrTimeout) || errors.Is(err, context.DeadlineExceeded) {
		return nil
	}
	return err
}

// PreviewStart starts the live preview; PreviewFrame returns its latest JPEG.
func (c *Cameras) PreviewStart(id string) error {
	if !c.wifi(context.Background(), id) {
		return ErrWiFiNotJoined
	}
	ctx, cancel := context.WithCancel(context.Background())
	c.mu.Lock()
	if c.preview != nil {
		c.preview()
	}
	c.preview, c.frame = cancel, nil
	c.mu.Unlock()
	go func() {
		err := c.osc.Preview(ctx, func(j []byte) {
			c.mu.Lock()
			c.frame = j
			c.mu.Unlock()
		})
		if err != nil && ctx.Err() == nil {
			c.log("preview ended: " + err.Error())
		}
	}()
	return nil
}

// PreviewStop stops the live preview.
func (c *Cameras) PreviewStop(string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.preview != nil {
		c.preview()
		c.preview, c.frame = nil, nil
	}
}

// PreviewFrame returns the latest preview JPEG, or nil.
func (c *Cameras) PreviewFrame(string) []byte {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.frame
}

// SetBluetooth switches Bluetooth control. Off closes every link.
func (c *Cameras) SetBluetooth(on bool) {
	c.mu.Lock()
	c.bluetooth = on
	var ids []string
	var links []Link
	for id, cam := range c.cams {
		if cam.ble != nil {
			ids, links = append(ids, id), append(links, cam.link)
		}
	}
	c.mu.Unlock()
	if on {
		return
	}
	for i, id := range ids {
		links[i].Close()
		c.Detached(id, ErrBluetoothOff)
	}
}

// Close stops everything.
func (c *Cameras) Close() {
	c.PreviewStop("")
	c.SetBluetooth(false)
}
