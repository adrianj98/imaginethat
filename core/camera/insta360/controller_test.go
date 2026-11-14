package insta360

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

const optionsReply = `{"name":"camera.getOptions","state":"done","results":{"options":{
	"captureMode":"video","captureModeSupport":["image","video","interval"],
	"batteryLevel":0.81,"remainingSpace":2000000000}}}`

type events struct {
	mu sync.Mutex
	n  int
}

func (e *events) emit(Event) { e.mu.Lock(); e.n++; e.mu.Unlock() }
func (e *events) count() int  { e.mu.Lock(); defer e.mu.Unlock(); return e.n }

func testCameras(t *testing.T, bluetooth bool, osc map[string]string) (*Cameras, *oscServer, *events) {
	t.Helper()
	ev := &events{}
	base := "http://127.0.0.1:1" // nothing listens: unreachable
	var s *oscServer
	if osc != nil {
		s = &oscServer{replies: osc}
		srv := httptest.NewServer(http.HandlerFunc(s.handler))
		t.Cleanup(srv.Close)
		base = srv.URL
	}
	c := New(Options{Bluetooth: bluetooth, OSCBase: base, Emit: ev.emit})
	c.newBLE = func(l Link, note func(Frame), log func(string)) *BLE {
		b := fastBLE(l, note, log)
		b.silentAfter = time.Hour
		b.timeout = 300 * time.Millisecond
		return b
	}
	c.goneAfter = 100 * time.Millisecond
	t.Cleanup(c.Close)
	return c, s, ev
}

// answering makes a fake link that answers every command with 200 and body.
// Replies go out whole and in order, as Bluetooth notifications do.
func answering(c *Cameras, id string, body []byte) *fakeLink {
	l := &fakeLink{}
	var deliver sync.Mutex
	l.onWrite = func(f []byte) {
		if len(f) < 16 || f[4] != typeMessage {
			return
		}
		r := append([]byte(nil), f...)
		r[7], r[8] = byte(StatusOK), 0
		r = withLength(append(r[4:16], body...))
		go func() {
			deliver.Lock()
			defer deliver.Unlock()
			for _, ch := range Chunks(r) {
				c.Deliver(id, Spec().Notify, ch)
			}
		}()
	}
	return l
}

func TestBluetoothOffMakesNoLinkCalls(t *testing.T) {
	c, _, _ := testCameras(t, false, map[string]string{"camera.getOptions": optionsReply})
	l := &fakeLink{}
	if _, err := c.Attach("X5 3SE4WG", l); !errors.Is(err, ErrBluetoothOff) {
		t.Fatalf("Attach: %v", err)
	}
	if l.calls != 0 {
		t.Errorf("%d link calls", l.calls)
	}
	set, err := c.Settings(context.Background(), "")
	if err != nil || len(set) == 0 || set[0].Value != "video" {
		t.Errorf("Settings with Bluetooth off: %+v, %v", set, err)
	}
}

func TestShutterRoutes(t *testing.T) {
	c, s, _ := testCameras(t, true, map[string]string{
		"camera.getOptions":   optionsReply,
		"camera.startCapture": `{"state":"done"}`,
		"camera.takePicture":  `{"state":"inProgress","id":"1"}`,
	})
	var id string
	l := answering(c, "X5 3SE4WG", nil)
	id, err := c.Attach("X5 3SE4WG", l)
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	if err := c.Shutter(ctx, id, "start"); err != nil {
		t.Fatal(err)
	}
	var sawStart bool
	for _, f := range l.messages() {
		if f[7] == byte(StartCapture) && f[4] == typeMessage {
			sawStart = true
		}
	}
	if !sawStart || len(s.bodies) != 0 {
		t.Errorf("start over Bluetooth: %v; OSC requests %q", sawStart, s.bodies)
	}
	// Photo always goes over Wi-Fi: the X5 ignores TAKE_PICTURE over Bluetooth.
	if err := c.Shutter(ctx, id, "photo"); err != nil {
		t.Fatal(err)
	}
	if len(s.bodies) != 1 || !strings.Contains(s.bodies[0], "camera.takePicture") {
		t.Errorf("photo: OSC requests %q", s.bodies)
	}
	// Without Bluetooth, start goes over Wi-Fi.
	c.Detached(id, nil)
	if err := c.Shutter(ctx, id, "start"); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(s.bodies[len(s.bodies)-1], "camera.startCapture") {
		t.Errorf("start over Wi-Fi: %q", s.bodies)
	}
	if err := c.Shutter(ctx, id, "rewind"); !errors.Is(err, ErrNotAllowed) {
		t.Errorf("unknown action: %v", err)
	}
}

func TestShutterNoRoute(t *testing.T) {
	c, _, _ := testCameras(t, true, nil)
	var id string
	id, _ = c.Attach("X5 3SE4WG", answering(c, "X5 3SE4WG", nil))
	c.Detached(id, nil)
	if err := c.Shutter(context.Background(), id, "start"); !errors.Is(err, ErrNoRoute) {
		t.Errorf("start with no link: %v", err)
	}
	if err := c.Shutter(context.Background(), id, "photo"); !errors.Is(err, ErrNoRoute) {
		t.Errorf("photo with no Wi-Fi: %v", err)
	}
}

func TestRecordingFromNotifications(t *testing.T) {
	c, _, ev := testCameras(t, true, nil)
	var id string
	id, _ = c.Attach("X5 3SE4WG", answering(c, "X5 3SE4WG", mustHex(t, "0a06080010005000")))
	time.Sleep(30 * time.Millisecond)
	before := ev.count()
	reply(c.cams[id].ble, mustHex(t, "16000000040000102002ff8a43f40000081810003800"))
	st, _ := c.Status(id)
	if !st.Recording || st.RecordingSince.IsZero() {
		t.Errorf("recording not set: %+v", st)
	}
	reply(c.cams[id].ble, mustHex(t, "16000000040000102002ff8a43f40000080010003800"))
	st, _ = c.Status(id)
	if st.Recording || !st.RecordingSince.IsZero() {
		t.Errorf("recording not cleared: %+v", st)
	}
	if ev.count() < before+2 {
		t.Errorf("events %d -> %d", before, ev.count())
	}
}

func TestStopSetsLastFile(t *testing.T) {
	c, _, _ := testCameras(t, true, nil)
	var id string
	body := mustHex(t, "0a300a2e2f4443494d2f43616d65726130312f5649445f32303138313030355f3139323430335f30305f3031302e696e7376")
	id, _ = c.Attach("X5 3SE4WG", answering(c, "X5 3SE4WG", body))
	if err := c.Shutter(context.Background(), id, "stop"); err != nil {
		t.Fatal(err)
	}
	st, _ := c.Status(id)
	if st.LastFile != "/DCIM/Camera01/VID_20181005_192403_00_010.insv" {
		t.Errorf("LastFile %q", st.LastFile)
	}
}

func TestSettingsFromOptions(t *testing.T) {
	c, _, _ := testCameras(t, true, map[string]string{"camera.getOptions": optionsReply, "camera.setOptions": `{"state":"done"}`})
	var id string
	id, _ = c.Attach("X5 3SE4WG", answering(c, "X5 3SE4WG", nil))
	set, err := c.Settings(context.Background(), id)
	if err != nil {
		t.Fatal(err)
	}
	if len(set) != 1 || set[0].Key != "captureMode" || set[0].Value != "video" || len(set[0].Choices) != 3 || !set[0].NeedsWiFi {
		t.Errorf("settings %+v", set)
	}
	st, _ := c.Status(id)
	if !st.WiFi || st.Battery != 81 || st.FreeBytes != 2000000000 {
		t.Errorf("status after options %+v", st)
	}
	if err := c.Set(context.Background(), id, "captureMode", "image"); err != nil {
		t.Error(err)
	}
	if err := c.Set(context.Background(), id, "delete", "all"); !errors.Is(err, ErrNotAllowed) {
		t.Errorf("unknown setting: %v", err)
	}
}

func TestSettingsWithoutWiFi(t *testing.T) {
	c, _, _ := testCameras(t, true, nil)
	var id string
	id, _ = c.Attach("X5 3SE4WG", answering(c, "X5 3SE4WG", nil))
	set, err := c.Settings(context.Background(), id)
	if err != nil || len(set) != 1 || set[0].Value != "" || !set[0].NeedsWiFi {
		t.Errorf("settings %+v, %v", set, err)
	}
	if err := c.Set(context.Background(), id, "captureMode", "image"); !errors.Is(err, ErrWiFiNotJoined) {
		t.Errorf("Set without Wi-Fi: %v", err)
	}
}

func TestPreviewNeedsWiFi(t *testing.T) {
	c, _, _ := testCameras(t, true, nil)
	if err := c.PreviewStart(""); !errors.Is(err, ErrWiFiNotJoined) {
		t.Errorf("PreviewStart: %v", err)
	}
}

func TestPreviewKeepsLatestFrame(t *testing.T) {
	c, _, _ := testCameras(t, true, map[string]string{})
	if err := c.PreviewStart(""); err != nil {
		t.Fatal(err)
	}
	time.Sleep(60 * time.Millisecond)
	f := c.PreviewFrame("")
	c.PreviewStop("")
	if len(f) != 5 || f[0] != 0xFF {
		t.Errorf("frame %x", f)
	}
}

func TestWiFiOnHasNoReply(t *testing.T) {
	c, _, _ := testCameras(t, true, nil)
	l := &fakeLink{} // never answers, as the X5 does for OPEN_CAMERA_WIFI
	id, _ := c.Attach("X5 3SE4WG", l)
	if err := c.WiFiOn(context.Background(), id); err != nil {
		t.Errorf("WiFiOn: %v", err)
	}
	var sent bool
	for _, f := range l.messages() {
		if f[4] == typeMessage && f[7] == byte(OpenWiFi) {
			sent = true
		}
	}
	if !sent {
		t.Error("OPEN_CAMERA_WIFI not sent")
	}
}

func TestDetachedCameraKeptUntilGone(t *testing.T) {
	c, _, _ := testCameras(t, true, nil)
	var id string
	id, _ = c.Attach("X5 3SE4WG", answering(c, "X5 3SE4WG", nil))
	c.Detached(id, nil)
	if l := c.List(); len(l) != 1 || l[0].Bluetooth {
		t.Errorf("right after detach: %+v", l)
	}
	time.Sleep(150 * time.Millisecond)
	if l := c.List(); len(l) != 0 {
		t.Errorf("after goneAfter: %+v", l)
	}
	// Seen again: attached under the same ID.
	var id2 string
	id2, _ = c.Attach("X5 3SE4WG", answering(c, "X5 3SE4WG", nil))
	if id2 != id {
		t.Errorf("reattach id %q, want %q", id2, id)
	}
}

func TestSetBluetoothOffClosesLinks(t *testing.T) {
	c, _, _ := testCameras(t, true, nil)
	var id string
	l := answering(c, "X5 3SE4WG", nil)
	id, _ = c.Attach("X5 3SE4WG", l)
	c.SetBluetooth(false)
	l.mu.Lock()
	closed := l.closed
	l.mu.Unlock()
	st, _ := c.Status(id)
	if !closed || st.Bluetooth {
		t.Errorf("closed %v, status %+v", closed, st)
	}
	if _, err := c.Attach("X5 3SE4WG", &fakeLink{}); !errors.Is(err, ErrBluetoothOff) {
		t.Errorf("Attach after off: %v", err)
	}
}

// The status query sent on attach must not undo a state change that happened
// while it was in flight.
func TestStatusQueryDoesNotOverrideNewerState(t *testing.T) {
	c, _, _ := testCameras(t, true, nil)
	id := "X5 3SE4WG"
	l := &fakeLink{}
	var deliver sync.Mutex
	l.onWrite = func(f []byte) {
		if len(f) < 16 || f[4] != typeMessage {
			return
		}
		r := append([]byte(nil), f...)
		r[7], r[8] = byte(StatusOK), 0
		delay := time.Duration(0)
		if Code(f[7]) == CaptureStatus {
			r = withLength(append(r[4:16], mustHex(t, "0a06080010005000")...)) // idle
			delay = 60 * time.Millisecond
		}
		go func() {
			time.Sleep(delay)
			deliver.Lock()
			defer deliver.Unlock()
			for _, ch := range Chunks(r) {
				c.Deliver(id, Spec().Notify, ch)
			}
		}()
	}
	if _, err := c.Attach(id, l); err != nil {
		t.Fatal(err)
	}
	if err := c.Shutter(context.Background(), id, "start"); err != nil {
		t.Fatal(err)
	}
	time.Sleep(120 * time.Millisecond)
	if st, _ := c.Status(id); !st.Recording {
		t.Errorf("a late idle status reply undid the start: %+v", st)
	}
}

// Two presses before the first is answered send one command, not two.
func TestShutterNeverSentTwice(t *testing.T) {
	c, _, _ := testCameras(t, true, nil)
	id := "X5 3SE4WG"
	l := &fakeLink{}
	var deliver sync.Mutex
	l.onWrite = func(f []byte) {
		if len(f) < 16 || f[4] != typeMessage {
			return
		}
		r := append([]byte(nil), f...)
		r[7], r[8] = byte(StatusOK), 0
		go func() {
			time.Sleep(80 * time.Millisecond)
			deliver.Lock()
			defer deliver.Unlock()
			for _, ch := range Chunks(r) {
				c.Deliver(id, Spec().Notify, ch)
			}
		}()
	}
	if _, err := c.Attach(id, l); err != nil {
		t.Fatal(err)
	}
	time.Sleep(120 * time.Millisecond) // let the attach-time status query finish
	errs := make(chan error, 2)
	for i := 0; i < 2; i++ {
		go func() { errs <- c.Shutter(context.Background(), id, "start") }()
	}
	var ok, busy int
	for i := 0; i < 2; i++ {
		switch err := <-errs; {
		case err == nil:
			ok++
		case errors.Is(err, ErrBusy):
			busy++
		default:
			t.Errorf("Shutter: %v", err)
		}
	}
	starts := 0
	for _, f := range l.messages() {
		if f[4] == typeMessage && Code(f[7]) == StartCapture {
			starts++
		}
	}
	if ok != 1 || busy != 1 || starts != 1 {
		t.Errorf("ok %d, busy %d, START frames %d; want 1, 1, 1", ok, busy, starts)
	}
	// Once answered, the next press goes through.
	if err := c.Shutter(context.Background(), id, "stop"); err != nil {
		t.Errorf("Shutter after the first finished: %v", err)
	}
}

// With the camera's Wi-Fi joined and no Bluetooth, the watcher lists the
// camera under its Bluetooth name, so Wi-Fi controls are reachable.
func TestWatchFindsAWiFiOnlyCamera(t *testing.T) {
	c, s, ev := testCameras(t, false, map[string]string{"camera.takePicture": `{"state":"done"}`})
	c.wifiEvery = 20 * time.Millisecond
	c.WatchWiFi(true)
	waitFor(t, "a Wi-Fi camera", func() bool { l := c.List(); return len(l) == 1 && l[0].WiFi })
	st := c.List()[0]
	if st.ID != "X5 3SE4WG" || st.Bluetooth {
		t.Errorf("Wi-Fi camera %+v", st)
	}
	if err := c.Shutter(context.Background(), st.ID, "photo"); err != nil {
		t.Errorf("photo on the Wi-Fi camera: %v", err)
	}
	if !strings.Contains(strings.Join(s.bodies, " "), "camera.takePicture") {
		t.Errorf("OSC requests %q", s.bodies)
	}
	if ev.count() == 0 {
		t.Error("no event")
	}
	c.WatchWiFi(false)
}

// A camera on Bluetooth notices its Wi-Fi being joined without any command.
func TestWatchMarksWiFiOnAttachedCamera(t *testing.T) {
	c, _, _ := testCameras(t, true, map[string]string{})
	c.wifiEvery = 20 * time.Millisecond
	id, _ := c.Attach("X5 3SE4WG", answering(c, "X5 3SE4WG", nil))
	c.WatchWiFi(true)
	defer c.WatchWiFi(false)
	waitFor(t, "Wi-Fi on the attached camera", func() bool { st, _ := c.Status(id); return st.WiFi && st.Bluetooth })
	if n := len(c.List()); n != 1 {
		t.Errorf("%d cameras, want the one attached", n)
	}
}

// A camera that lost Bluetooth stays listed while its Wi-Fi answers, and
// goes once neither link does.
func TestCameraKeptWhileOnWiFi(t *testing.T) {
	ev := &events{}
	s := &oscServer{replies: map[string]string{}}
	srv := httptest.NewServer(http.HandlerFunc(s.handler))
	c := New(Options{Bluetooth: true, OSCBase: srv.URL, Emit: ev.emit})
	c.newBLE = func(l Link, note func(Frame), log func(string)) *BLE {
		b := fastBLE(l, note, log)
		b.silentAfter = time.Hour
		return b
	}
	c.goneAfter, c.wifiEvery = 50*time.Millisecond, 20*time.Millisecond
	defer c.Close()
	id, _ := c.Attach("X5 3SE4WG", answering(c, "X5 3SE4WG", nil))
	c.WatchWiFi(true)
	defer c.WatchWiFi(false)
	waitFor(t, "Wi-Fi", func() bool { st, _ := c.Status(id); return st.WiFi })
	c.Detached(id, nil)
	time.Sleep(120 * time.Millisecond)
	if l := c.List(); len(l) != 1 {
		t.Fatalf("camera on Wi-Fi dropped: %+v", l)
	}
	srv.Close()
	waitFor(t, "the camera to go", func() bool { return len(c.List()) == 0 })
}

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// Every socket to the camera's Wi-Fi goes through the app's socket hook, so
// Android can bind it to the camera's network.
func TestSocketControlUsedForOSC(t *testing.T) {
	s := &oscServer{replies: map[string]string{"camera.getOptions": optionsReply}}
	srv := httptest.NewServer(http.HandlerFunc(s.handler))
	defer srv.Close()
	var mu sync.Mutex
	var fds []uintptr
	c := New(Options{OSCBase: srv.URL, SocketControl: func(fd uintptr) error {
		mu.Lock()
		defer mu.Unlock()
		fds = append(fds, fd)
		return nil
	}})
	defer c.Close()
	if _, err := c.Settings(context.Background(), "x"); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(fds) == 0 || fds[0] == 0 {
		t.Errorf("socket hook calls %v", fds)
	}
}

// A hook that refuses fails the request instead of going out another way.
func TestSocketControlRefusalFailsTheRequest(t *testing.T) {
	s := &oscServer{replies: map[string]string{}}
	srv := httptest.NewServer(http.HandlerFunc(s.handler))
	defer srv.Close()
	c := New(Options{OSCBase: srv.URL, SocketControl: func(uintptr) error { return errors.New("no camera network") }})
	defer c.Close()
	if err := c.PreviewStart("x"); !errors.Is(err, ErrWiFiNotJoined) {
		t.Errorf("PreviewStart with a refusing hook: %v", err)
	}
}

// A camera that goes silent is marked off Bluetooth by the controller itself,
// without waiting for the platform to report the drop.
func TestSilentCameraLeavesBluetooth(t *testing.T) {
	c, _, _ := testCameras(t, true, nil)
	c.newBLE = func(l Link, note func(Frame), log func(string)) *BLE {
		b := fastBLE(l, note, log)
		b.silentAfter = 60 * time.Millisecond
		return b
	}
	l := &fakeLink{} // never sends anything back
	id, err := c.Attach("X5 3SE4WG", l)
	if err != nil {
		t.Fatal(err)
	}
	waitFor(t, "the silent camera to leave Bluetooth", func() bool { st, _ := c.Status(id); return !st.Bluetooth })
	l.mu.Lock()
	closed := l.closed
	l.mu.Unlock()
	if !closed {
		t.Error("link not closed")
	}
}

// A preview nobody reads frames from stops by itself, so a screen that went
// away without stopping it does not leave the stream running.
func TestUnwatchedPreviewStops(t *testing.T) {
	c, _, _ := testCameras(t, true, map[string]string{})
	c.previewIdle = 80 * time.Millisecond
	if err := c.PreviewStart("x"); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "the unread preview to stop", func() bool {
		c.mu.Lock()
		defer c.mu.Unlock()
		return c.preview == nil
	})
}

// A preview that dies clears its last frame and says why on the camera.
func TestDeadPreviewClearsFrameAndReports(t *testing.T) {
	s := &oscServer{replies: map[string]string{}}
	srv := httptest.NewServer(http.HandlerFunc(s.handler))
	c := New(Options{Bluetooth: true, OSCBase: srv.URL})
	defer c.Close()
	id, _ := c.Attach("X5 3SE4WG", answering(c, "X5 3SE4WG", nil))
	if err := c.PreviewStart(id); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "a frame", func() bool { return c.PreviewFrame(id) != nil })
	srv.CloseClientConnections()
	srv.Close()
	waitFor(t, "the dead preview to clear", func() bool { return c.PreviewFrame(id) == nil })
	if st, _ := c.Status(id); !strings.Contains(st.Error, "Live preview stopped") {
		t.Errorf("status error %q", st.Error)
	}
}
