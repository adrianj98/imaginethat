//go:build shimtest

package main

/*
#include <stdlib.h>
#include "shim.h"

extern char* tCamWrite(void* ctx, int64_t link, char* chr, void* data, int64_t size);
extern DecryptResult tCamRead(void* ctx, int64_t link, char* chr);
extern void tCamClose(void* ctx, int64_t link);
extern void tCamEmit(void* ctx, char* event);
*/
import "C"

import (
	"encoding/binary"
	"sync"
	"unsafe"

	"github.com/adrianm/imagethat/core/camera/insta360"
)

// tCam is the app's side of the camera list, as the tests see it. A link
// answers each command with a reply of status `answer` (0 for silence).
var tCam struct {
	sync.Mutex
	deliver   sync.Mutex // replies go out whole and in order
	written  map[int64][]byte // whole stream per link
	closed   map[int64]bool
	events   []string
	answer   uint16
	failWrite bool
	ids      map[int64]string
}

//export tCamWrite
func tCamWrite(ctx unsafe.Pointer, link C.int64_t, chr *C.char, data unsafe.Pointer, size C.int64_t) *C.char {
	b := C.GoBytes(data, C.int(size))
	tCam.Lock()
	if tCam.failWrite {
		tCam.Unlock()
		return C.CString("link gone")
	}
	l := int64(link)
	tCam.written[l] = append(tCam.written[l], b...)
	all := tCam.written[l]
	answer, id := tCam.answer, tCam.ids[l]
	tCam.Unlock()
	// Answer a message frame once it is complete.
	if answer == 0 {
		return nil
	}
	start := 0
	for start+4 <= len(all) {
		n := int(binary.LittleEndian.Uint32(all[start:]))
		if start+n > len(all) {
			break
		}
		if start+n == len(all) && all[start+4] == 4 {
			r := append([]byte(nil), all[start:start+n]...)
			binary.LittleEndian.PutUint16(r[7:9], answer)
			go func() {
				tCam.deliver.Lock()
				defer tCam.deliver.Unlock()
				for _, c := range insta360.Chunks(r) {
					tCameraDeliver(id, "be82", c)
				}
			}()
		}
		start += n
	}
	return nil
}

//export tCamRead
func tCamRead(ctx unsafe.Pointer, link C.int64_t, chr *C.char) C.DecryptResult {
	return C.DecryptResult{error: C.CString("not readable on this platform")}
}

//export tCamClose
func tCamClose(ctx unsafe.Pointer, link C.int64_t) {
	tCam.Lock()
	defer tCam.Unlock()
	tCam.closed[int64(link)] = true
}

//export tCamEmit
func tCamEmit(ctx unsafe.Pointer, event *C.char) {
	tCam.Lock()
	defer tCam.Unlock()
	tCam.events = append(tCam.events, C.GoString(event))
}

func tResetCamera() {
	if c := cameras.Swap(nil); c != nil {
		c.Close()
	}
	tCam.Lock()
	defer tCam.Unlock()
	tCam.written, tCam.closed, tCam.ids = map[int64][]byte{}, map[int64]bool{}, map[int64]string{}
	tCam.events, tCam.answer, tCam.failWrite = nil, 0xC8, false
}

func tCameraInit(bluetooth bool) int {
	on := C.int(0)
	if bluetooth {
		on = 1
	}
	host := C.CameraHost{
		write: C.CameraLinkWriteFn(C.tCamWrite),
		read:  C.CameraLinkReadFn(C.tCamRead),
		close: C.CameraLinkCloseFn(C.tCamClose),
		emit:  C.SourceEmitFn(C.tCamEmit),
	}
	return int(CameraInit(host, on))
}

func cs(s string) (*C.char, func()) {
	c := C.CString(s)
	return c, func() { C.free(unsafe.Pointer(c)) }
}

func goResult(r *C.char) string {
	defer SourceFree(r)
	return C.GoString(r)
}

func tCameraLinkSpec() string { return goResult(CameraLinkSpec()) }
func tCameraList() string     { return goResult(CameraList()) }

func tCameraAttach(name string, link int64) string {
	tCam.Lock()
	tCam.ids[link] = name
	tCam.Unlock()
	n, f := cs(name)
	defer f()
	return goResult(CameraAttach(n, C.int64_t(link)))
}

func tCameraDeliver(id, chr string, data []byte) {
	i, f := cs(id)
	defer f()
	c, g := cs(chr)
	defer g()
	CameraDeliver(i, c, C.CBytes(data), C.int64_t(len(data)))
}

func tCameraDetached(id string) {
	i, f := cs(id)
	defer f()
	e, g := cs("")
	defer g()
	CameraDetached(i, e)
}

func tCameraStatus(id string) string {
	i, f := cs(id)
	defer f()
	return goResult(CameraStatus(i))
}

func tCameraShutter(id, action string) string {
	i, f := cs(id)
	defer f()
	a, g := cs(action)
	defer g()
	return goResult(CameraShutter(i, a))
}

func tCameraWiFiOn(id string) string {
	i, f := cs(id)
	defer f()
	return goResult(CameraWiFiOn(i))
}

func tCameraPreviewStart(id string) string {
	i, f := cs(id)
	defer f()
	return goResult(CameraPreviewStart(i))
}

func tCameraSettings(id string) string {
	i, f := cs(id)
	defer f()
	return goResult(CameraSettings(i))
}

func tCameraSetBluetooth(on bool) {
	v := C.int(0)
	if on {
		v = 1
	}
	CameraSetBluetooth(v)
}

func tCamWritten(link int64) []byte {
	tCam.Lock()
	defer tCam.Unlock()
	return append([]byte(nil), tCam.written[link]...)
}

func tCamClosed(link int64) bool {
	tCam.Lock()
	defer tCam.Unlock()
	return tCam.closed[link]
}

func tCamSet(answer uint16, failWrite bool) {
	tCam.Lock()
	defer tCam.Unlock()
	tCam.answer, tCam.failWrite = answer, failWrite
}

func tCameraWatchWiFi(on bool) {
	v := C.int(0)
	if on {
		v = 1
	}
	CameraWatchWiFi(v)
}
