package mobile

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"

	"errors"
	"github.com/adrianm/imagethat/core/camera/insta360"
	"strings"
	"sync"
	"testing"
	"time"
)

// kotlinLink stands in for the Kotlin Bluetooth link: it answers every
// command frame with 200, as the X5 does.
type kotlinLink struct {
	mu      sync.Mutex
	deliver sync.Mutex // replies go out whole and in order
	stream  []byte
	closed  bool
	cams    *Cameras
	id      string
	written []byte
}

func (l *kotlinLink) Write(char string, data []byte) error {
	l.mu.Lock()
	l.stream = append(l.stream, data...)
	l.written = append(l.written, data...)
	var reply []byte
	if n := len(l.stream); n >= 4 {
		size := int(l.stream[0]) | int(l.stream[1])<<8
		if n >= size {
			frame := l.stream[:size]
			l.stream = l.stream[size:]
			if frame[4] == 4 {
				reply = append([]byte(nil), frame...)
				reply[7], reply[8] = 0xC8, 0
			}
		}
	}
	cams, id := l.cams, l.id
	l.mu.Unlock()
	if reply != nil {
		go func() {
			l.deliver.Lock()
			defer l.deliver.Unlock()
			cams.Deliver(id, "be82", reply)
		}()
	}
	return nil
}

func (l *kotlinLink) Read(char string) ([]byte, error) {
	if char == "2a19" {
		return []byte{64}, nil
	}
	return nil, errors.New("not readable")
}

func (l *kotlinLink) Close() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.closed = true
	return nil
}

type listener struct {
	mu     sync.Mutex
	events []string
}

func (l *listener) OnEvent(kind, id string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.events = append(l.events, kind+":"+id)
}

func newTestCameras(t *testing.T, bluetooth bool) (*Cameras, *listener) {
	t.Helper()
	ls := &listener{}
	c := newCameras(bluetooth, ls, nil, "http://127.0.0.1:1")
	t.Cleanup(c.Close)
	return c, ls
}

func TestCamerasLinkSpec(t *testing.T) {
	c, _ := newTestCameras(t, true)
	var spec struct{ NamePrefix, Service, Write, Notify, BatteryService, BatteryLevel string }
	if err := json.Unmarshal([]byte(c.LinkSpecJSON()), &spec); err != nil {
		t.Fatal(err)
	}
	if spec.NamePrefix != "X5 " || spec.Service != "be80" || spec.Notify != "be82" || spec.BatteryLevel != "2a19" {
		t.Errorf("spec %+v", spec)
	}
}

func TestCamerasAttachShutterStatus(t *testing.T) {
	c, ls := newTestCameras(t, true)
	link := &kotlinLink{cams: c, id: "X5 3SE4WG"}
	id, err := c.Attach("X5 3SE4WG", link)
	if err != nil || id != "X5 3SE4WG" {
		t.Fatalf("Attach = %q, %v", id, err)
	}
	if err := c.Shutter(id, "start"); err != nil {
		t.Fatal(err)
	}
	link.mu.Lock()
	wrote := string(link.written)
	link.mu.Unlock()
	if !strings.Contains(wrote, string([]byte{0x04, 0, 0, 0x04, 0x00, 0x02})) {
		t.Errorf("START_CAPTURE not written")
	}
	// Android exposes the standard battery service, unlike macOS.
	deadline := time.Now().Add(2 * time.Second)
	var st struct {
		ID        string
		Recording bool
		Battery   int
		Bluetooth bool
	}
	for {
		js, err := c.StatusJSON(id)
		if err != nil {
			t.Fatal(err)
		}
		json.Unmarshal([]byte(js), &st)
		if st.Battery == 64 || time.Now().After(deadline) {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if !st.Recording || st.Battery != 64 || !st.Bluetooth {
		t.Errorf("status %+v", st)
	}
	var list []struct{ ID string }
	json.Unmarshal([]byte(c.ListJSON()), &list)
	if len(list) != 1 || list[0].ID != id {
		t.Errorf("list %+v", list)
	}
	ls.mu.Lock()
	n := len(ls.events)
	ls.mu.Unlock()
	if n == 0 {
		t.Error("no events")
	}
}

func TestCamerasErrorsCarryCodes(t *testing.T) {
	c, _ := newTestCameras(t, false)
	if _, err := c.Attach("X5 3SE4WG", &kotlinLink{}); err == nil || !strings.HasPrefix(err.Error(), "bluetooth_off: ") {
		t.Errorf("Attach with Bluetooth off: %v", err)
	}
	if _, err := c.StatusJSON("X5 NOPE"); err == nil || !strings.HasPrefix(err.Error(), "not_found: ") {
		t.Errorf("StatusJSON unknown: %v", err)
	}
	if err := c.PreviewStart("x"); err == nil || !strings.HasPrefix(err.Error(), "wifi_not_joined: ") {
		t.Errorf("PreviewStart: %v", err)
	}
	if err := c.Shutter("x", "rewind"); err == nil || !strings.HasPrefix(err.Error(), "not_allowed: ") {
		t.Errorf("Shutter rewind: %v", err)
	}
	js, err := c.SettingsJSON("x")
	if err != nil || !strings.Contains(js, `"key":"captureMode"`) {
		t.Errorf("SettingsJSON: %s, %v", js, err)
	}
	if f := c.PreviewFrame("x"); f != nil {
		t.Errorf("frame %x", f)
	}
}

func TestCamerasSetBluetoothOff(t *testing.T) {
	c, _ := newTestCameras(t, true)
	link := &kotlinLink{cams: c, id: "X5 3SE4WG"}
	id, _ := c.Attach("X5 3SE4WG", link)
	c.SetBluetooth(false)
	link.mu.Lock()
	closed := link.closed
	link.mu.Unlock()
	if !closed {
		t.Error("link not closed")
	}
	c.Detached(id, "gone")
	if err := c.Shutter(id, "start"); err == nil || !strings.HasPrefix(err.Error(), "no_route: ") {
		t.Errorf("Shutter after detach: %v", err)
	}
}

type binder struct {
	mu  sync.Mutex
	fds []int64
}

func (b *binder) Bind(fd int64) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.fds = append(b.fds, fd)
	return nil
}

// Kotlin binds every socket Go opens to the camera's Wi-Fi.
func TestCamerasBindSocketsThroughTheApp(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"model":"Insta360 X5","serialNumber":"IAHYA2503SE4WG"}`))
	}))
	defer srv.Close()
	b := &binder{}
	c := newCameras(false, &listener{}, b, srv.URL)
	defer c.Close()
	c.WatchWiFi(true)
	deadline := time.Now().Add(3 * time.Second)
	for !strings.Contains(c.ListJSON(), `"id":"X5 3SE4WG"`) && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	c.WatchWiFi(false)
	if !strings.Contains(c.ListJSON(), `"wifi":true`) {
		t.Errorf("Wi-Fi camera not listed: %s", c.ListJSON())
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.fds) == 0 || b.fds[0] <= 0 {
		t.Errorf("Bind calls %v", b.fds)
	}
}

func TestCamerasBusyCode(t *testing.T) {
	if !strings.HasPrefix(wrapErr(insta360.ErrBusy).Error(), "busy: ") {
		t.Error("ErrBusy has no busy code")
	}
}
