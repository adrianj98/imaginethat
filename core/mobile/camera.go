package mobile

import (
	"context"
	"encoding/json"
	"errors"

	"github.com/adrianm/imagethat/core/camera/insta360"
)

// CameraLink is the app's Bluetooth connection to one camera (Kotlin, over
// BluetoothGatt). It only moves bytes: chunks of at most 20 bytes to a
// characteristic, and reads of one. char is a UUID from LinkSpecJSON.
type CameraLink interface {
	Write(char string, data []byte) error
	Read(char string) ([]byte, error)
	Close() error
}

// CameraListener hears that a camera changed. kind is "status"; the app then
// reads StatusJSON or ListJSON. Called on a Go thread.
type CameraListener interface {
	OnEvent(kind, id string)
}

// SocketBinder binds a socket Go opened to the camera's Wi-Fi network
// (Kotlin: Network.bindSocket). Go's sockets do not follow the process's
// bound network, so every socket to the camera comes through here first.
// Return nil and do nothing when the camera's network is not joined.
type SocketBinder interface {
	Bind(fd int64) error
}

// Cameras is the camera list (core/camera/insta360) for Android. Results are
// JSON; errors carry the codes of core/errcode ("bluetooth_off: ...").
type Cameras struct {
	c *insta360.Cameras
}

// NewCameras makes the camera list. bluetooth is false when Bluetooth control
// is switched off; binder may be nil.
func NewCameras(bluetooth bool, l CameraListener, binder SocketBinder) *Cameras {
	return newCameras(bluetooth, l, binder, insta360.DefaultOSCBase)
}

func newCameras(bluetooth bool, l CameraListener, binder SocketBinder, oscBase string) *Cameras {
	o := insta360.Options{Bluetooth: bluetooth, OSCBase: oscBase}
	if l != nil {
		o.Emit = func(e insta360.Event) { l.OnEvent(e.Kind, e.ID) }
	}
	if binder != nil {
		o.SocketControl = func(fd uintptr) error { return binder.Bind(int64(fd)) }
	}
	return &Cameras{c: insta360.New(o)}
}

// WatchWiFi checks the camera's Wi-Fi every few seconds while on; turn it
// on while the camera screen is showing.
func (c *Cameras) WatchWiFi(on bool) { c.c.WatchWiFi(on) }

func jsonOf(v any) string {
	raw, _ := json.Marshal(v)
	return string(raw)
}

// LinkSpecJSON is {"namePrefix","service","write","notify","batteryService","batteryLevel"}.
func (c *Cameras) LinkSpecJSON() string { return jsonOf(insta360.Spec()) }

// Attach starts controlling a camera the app has connected to and subscribed
// to. Returns the camera's ID.
func (c *Cameras) Attach(name string, link CameraLink) (string, error) {
	id, err := c.c.Attach(name, link)
	return id, wrapErr(err)
}

// Deliver passes one notification from the camera.
func (c *Cameras) Deliver(id, char string, data []byte) {
	c.c.Deliver(id, char, append([]byte(nil), data...))
}

// Detached tells Go a camera's Bluetooth connection dropped.
func (c *Cameras) Detached(id, reason string) { c.c.Detached(id, errors.New(reason)) }

// ListJSON is every camera in reach, as status objects.
func (c *Cameras) ListJSON() string { return jsonOf(c.c.List()) }

// StatusJSON is one camera's status.
func (c *Cameras) StatusJSON(id string) (string, error) {
	st, err := c.c.Status(id)
	if err != nil {
		return "", wrapErr(err)
	}
	return jsonOf(st), nil
}

// Shutter is "photo", "start" or "stop". It blocks until the camera answers.
func (c *Cameras) Shutter(id, action string) error {
	return wrapErr(c.c.Shutter(context.Background(), id, action))
}

// SettingsJSON is the settings the camera screen offers.
func (c *Cameras) SettingsJSON(id string) (string, error) {
	s, err := c.c.Settings(context.Background(), id)
	if err != nil {
		return "", wrapErr(err)
	}
	if s == nil {
		s = []insta360.Setting{}
	}
	return jsonOf(s), nil
}

// Set changes one offered setting.
func (c *Cameras) Set(id, key, value string) error {
	return wrapErr(c.c.Set(context.Background(), id, key, value))
}

// WiFiOn asks the camera to turn its Wi-Fi on.
func (c *Cameras) WiFiOn(id string) error { return wrapErr(c.c.WiFiOn(context.Background(), id)) }

// PreviewStart starts the live preview; it needs the camera's Wi-Fi.
func (c *Cameras) PreviewStart(id string) error { return wrapErr(c.c.PreviewStart(id)) }

// PreviewStop stops the live preview.
func (c *Cameras) PreviewStop(id string) { c.c.PreviewStop(id) }

// PreviewFrame is the latest preview JPEG, or nil.
func (c *Cameras) PreviewFrame(id string) []byte {
	f := c.c.PreviewFrame(id)
	if f == nil {
		return nil
	}
	return append([]byte(nil), f...)
}

// SetBluetooth switches Bluetooth control; off closes every link.
func (c *Cameras) SetBluetooth(on bool) { c.c.SetBluetooth(on) }

// Close stops everything.
func (c *Cameras) Close() { c.c.Close() }
