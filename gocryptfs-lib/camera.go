package main

/*
#include "shim.h"
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"sync"
	"sync/atomic"
	"unsafe"

	"github.com/adrianm/imagethat/core/camera/insta360"
)

// --- Cameras ----------------------------------------------------------------
//
// The exports prefixed Camera put core/camera/insta360 behind JSON. The app
// owns the Bluetooth connections; Go owns everything said over them.

var (
	cameras       atomic.Pointer[insta360.Cameras]
	cameraOSCBase = insta360.DefaultOSCBase

	errNoCameras = errors.New("camera: not initialised")
)

// cLink is one of the app's Bluetooth connections as an insta360.Link.
type cLink struct {
	host C.CameraHost
	id   C.int64_t
}

func (l *cLink) Write(char string, data []byte) error {
	var e *C.char
	onOwnThread(func() {
		c := C.CString(char)
		defer C.free(unsafe.Pointer(c))
		p := C.CBytes(data)
		defer C.free(p)
		e = C.call_CameraLinkWriteFn(l.host.write, l.host.ctx, l.id, c, p, C.int64_t(len(data)))
	})
	return hostErr(e)
}

func (l *cLink) Read(char string) ([]byte, error) {
	var r C.DecryptResult
	onOwnThread(func() {
		c := C.CString(char)
		defer C.free(unsafe.Pointer(c))
		r = C.call_CameraLinkReadFn(l.host.read, l.host.ctx, l.id, c)
	})
	defer GocryptfsFreeDecryptResult(r)
	if r.error != nil {
		return nil, errors.New(C.GoString(r.error))
	}
	if r.data == nil || r.size <= 0 {
		return nil, nil
	}
	return C.GoBytes(r.data, C.int(r.size)), nil
}

func (l *cLink) Close() error {
	onOwnThread(func() { C.call_CameraLinkCloseFn(l.host.close, l.host.ctx, l.id) })
	return nil
}

// cameraEvents passes events to the app in order, off the caller's thread.
type cameraEvents struct {
	host     C.CameraHost
	mu       sync.Mutex
	pending  []insta360.Event
	draining bool
}

func (q *cameraEvents) push(e insta360.Event) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.pending = append(q.pending, e)
	if !q.draining {
		q.draining = true
		go q.drain()
	}
}

func (q *cameraEvents) drain() {
	for {
		q.mu.Lock()
		if len(q.pending) == 0 {
			q.draining = false
			q.mu.Unlock()
			return
		}
		e := q.pending[0]
		q.pending = q.pending[1:]
		q.mu.Unlock()
		raw, _ := json.Marshal(e)
		s := C.CString(string(raw))
		C.call_SourceEmitFn(q.host.emit, q.host.ctx, s)
		C.free(unsafe.Pointer(s))
	}
}

var cameraHost C.CameraHost

func withCameras(fn func(c *insta360.Cameras) (any, error)) *C.char {
	c := cameras.Load()
	if c == nil {
		return resultJSON(nil, errNoCameras)
	}
	v, err := fn(c)
	return resultJSON(v, err)
}

// CameraInit creates the camera list once. bluetooth is 0 when Bluetooth
// control is switched off.
//
//export CameraInit
func CameraInit(host C.CameraHost, bluetooth C.int) C.int {
	if host.write == nil || host.read == nil || host.close == nil || host.emit == nil {
		return rcNoConfig
	}
	if cameras.Load() != nil {
		return rcExists
	}
	q := &cameraEvents{host: host}
	c := insta360.New(insta360.Options{Bluetooth: bluetooth != 0, OSCBase: cameraOSCBase, Emit: q.push})
	if !cameras.CompareAndSwap(nil, c) {
		c.Close()
		return rcExists
	}
	cameraHost = host
	return rcOK
}

// CameraLinkSpec returns the Bluetooth identifiers the app scans and
// connects with.
//
//export CameraLinkSpec
func CameraLinkSpec() *C.char { return resultJSON(insta360.Spec(), nil) }

// CameraAttach starts controlling a camera the app has connected to and
// subscribed to; link is the app's handle for the connection. Returns the
// camera's ID.
//
//export CameraAttach
func CameraAttach(name *C.char, link C.int64_t) *C.char {
	return withCameras(func(c *insta360.Cameras) (any, error) {
		return c.Attach(C.GoString(name), &cLink{host: cameraHost, id: link})
	})
}

// CameraDeliver passes one notification from the camera to Go. data is
// valid only during the call.
//
//export CameraDeliver
func CameraDeliver(id, chr *C.char, data unsafe.Pointer, size C.int64_t) {
	c := cameras.Load()
	if c == nil || size <= 0 {
		return
	}
	c.Deliver(C.GoString(id), C.GoString(chr), C.GoBytes(data, C.int(size)))
}

// CameraDetached tells Go a camera's Bluetooth connection dropped.
//
//export CameraDetached
func CameraDetached(id, reason *C.char) {
	if c := cameras.Load(); c != nil {
		c.Detached(C.GoString(id), errors.New(C.GoString(reason)))
	}
}

//export CameraList
func CameraList() *C.char {
	return withCameras(func(c *insta360.Cameras) (any, error) { return c.List(), nil })
}

//export CameraStatus
func CameraStatus(id *C.char) *C.char {
	return withCameras(func(c *insta360.Cameras) (any, error) { return c.Status(C.GoString(id)) })
}

// CameraShutter takes a photo or starts or stops recording: action is
// "photo", "start" or "stop". It blocks until the camera answers.
//
//export CameraShutter
func CameraShutter(id, action *C.char) *C.char {
	return withCameras(func(c *insta360.Cameras) (any, error) {
		return done(c.Shutter(context.Background(), C.GoString(id), C.GoString(action)))
	})
}

//export CameraSettings
func CameraSettings(id *C.char) *C.char {
	return withCameras(func(c *insta360.Cameras) (any, error) {
		s, err := c.Settings(context.Background(), C.GoString(id))
		return orEmpty(s), err
	})
}

//export CameraSet
func CameraSet(id, key, value *C.char) *C.char {
	return withCameras(func(c *insta360.Cameras) (any, error) {
		return done(c.Set(context.Background(), C.GoString(id), C.GoString(key), C.GoString(value)))
	})
}

//export CameraWiFiOn
func CameraWiFiOn(id *C.char) *C.char {
	return withCameras(func(c *insta360.Cameras) (any, error) {
		return done(c.WiFiOn(context.Background(), C.GoString(id)))
	})
}

//export CameraPreviewStart
func CameraPreviewStart(id *C.char) *C.char {
	return withCameras(func(c *insta360.Cameras) (any, error) { return done(c.PreviewStart(C.GoString(id))) })
}

//export CameraPreviewStop
func CameraPreviewStop(id *C.char) {
	if c := cameras.Load(); c != nil {
		c.PreviewStop(C.GoString(id))
	}
}

// CameraPreviewFrame returns the latest preview JPEG; size 0 means none yet.
//
//export CameraPreviewFrame
func CameraPreviewFrame(id *C.char) C.DecryptResult {
	c := cameras.Load()
	if c == nil {
		return C.DecryptResult{error: C.CString(errNoCameras.Error())}
	}
	// toCResult wipes what it is given, so give it a copy.
	return toCResult(append([]byte(nil), c.PreviewFrame(C.GoString(id))...))
}

// CameraSetBluetooth switches Bluetooth control; off closes every link.
//
//export CameraSetBluetooth
func CameraSetBluetooth(on C.int) {
	if c := cameras.Load(); c != nil {
		c.SetBluetooth(on != 0)
	}
}

// CameraWatchWiFi checks the camera's Wi-Fi every few seconds while on (1),
// so the app sees it joined or left, and finds a camera reachable only on
// Wi-Fi. The app turns it on while a camera panel is showing.
//
//export CameraWatchWiFi
func CameraWatchWiFi(on C.int) {
	if c := cameras.Load(); c != nil {
		c.WatchWiFi(on != 0)
	}
}
