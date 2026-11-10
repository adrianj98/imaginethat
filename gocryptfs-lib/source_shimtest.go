//go:build shimtest

package main

/*
#include <stdlib.h>
#include "shim.h"

extern DecryptResult tHostSecretGet(void* ctx, char* key);
extern char* tHostSecretSet(void* ctx, char* key, char* value);
extern char* tHostSecretDelete(void* ctx, char* key);
extern void tHostOpenURL(void* ctx, char* url);
extern void tHostEmit(void* ctx, char* event);
extern DecryptResult tHostDecodeImage(void* ctx, void* data, int64_t size, char* ext, int maxEdge);
extern DecryptResult tHostDecodeVideo(void* ctx, int64_t file, char* ext, int maxEdge);
*/
import "C"

import (
	"sync"
	"unsafe"
)

// tHost is the app's side of the Manager, as the tests see it.
var tHost struct {
	sync.Mutex
	secrets     map[string]string
	events      []string
	imageData   []byte
	imageExt    string
	videoData   []byte
	videoSize   int64
	videoFile   int64
	afterImage  []byte
	videoResult []byte
}

//export tHostSecretGet
func tHostSecretGet(ctx unsafe.Pointer, key *C.char) C.DecryptResult {
	tHost.Lock()
	defer tHost.Unlock()
	return toCResult([]byte(tHost.secrets[C.GoString(key)]))
}

//export tHostSecretSet
func tHostSecretSet(ctx unsafe.Pointer, key, value *C.char) *C.char {
	tHost.Lock()
	defer tHost.Unlock()
	tHost.secrets[C.GoString(key)] = C.GoString(value)
	return nil
}

//export tHostSecretDelete
func tHostSecretDelete(ctx unsafe.Pointer, key *C.char) *C.char {
	tHost.Lock()
	defer tHost.Unlock()
	delete(tHost.secrets, C.GoString(key))
	return nil
}

//export tHostOpenURL
func tHostOpenURL(ctx unsafe.Pointer, url *C.char) {}

//export tHostEmit
func tHostEmit(ctx unsafe.Pointer, event *C.char) {
	tHost.Lock()
	defer tHost.Unlock()
	tHost.events = append(tHost.events, C.GoString(event))
}

//export tHostDecodeImage
func tHostDecodeImage(ctx unsafe.Pointer, data unsafe.Pointer, size C.int64_t, ext *C.char, maxEdge C.int) C.DecryptResult {
	tHost.Lock()
	defer tHost.Unlock()
	tHost.imageData = C.GoBytes(data, C.int(size))
	tHost.imageExt = C.GoString(ext)
	return toCResult(append([]byte(nil), tHost.afterImage...))
}

// tHostDecodeVideo reads the file through the bridge, as the app's decoder does.
//
//export tHostDecodeVideo
func tHostDecodeVideo(ctx unsafe.Pointer, file C.int64_t, ext *C.char, maxEdge C.int) C.DecryptResult {
	size := SourceFileSize(file)
	data := make([]byte, int(size))
	var errOut *C.char
	n := SourceReadAt(file, 0, unsafe.Pointer(&data[0]), size, &errOut)
	tHost.Lock()
	defer tHost.Unlock()
	tHost.videoFile, tHost.videoSize = int64(file), int64(size)
	if n == size {
		tHost.videoData = data
	}
	return toCResult(append([]byte(nil), tHost.videoResult...))
}

func tSourceHost() C.SourceHost {
	return C.SourceHost{
		secretGet:    C.SourceSecretGetFn(C.tHostSecretGet),
		secretSet:    C.SourceSecretSetFn(C.tHostSecretSet),
		secretDelete: C.SourceSecretDeleteFn(C.tHostSecretDelete),
		openURL:      C.SourceOpenURLFn(C.tHostOpenURL),
		emit:         C.SourceEmitFn(C.tHostEmit),
		decodeImage:  C.SourceDecodeImageFn(C.tHostDecodeImage),
		decodeVideo:  C.SourceDecodeVideoFn(C.tHostDecodeVideo),
	}
}

// tResetSource forgets the Manager, so each test starts uninitialised.
func tResetSource() {
	bridge.Store(nil)
	tHost.Lock()
	defer tHost.Unlock()
	tHost.secrets = map[string]string{}
	tHost.events = nil
	tHost.imageData, tHost.imageExt, tHost.afterImage = nil, "", nil
	tHost.videoData, tHost.videoResult, tHost.videoFile, tHost.videoSize = nil, nil, 0, 0
}

// tDropManager forgets the Manager only, like a relaunch.
func tDropManager() { bridge.Store(nil) }

func tSourceInit(dir string) int {
	d := cstr(dir)
	defer C.free(unsafe.Pointer(d))
	return int(SourceManagerInit(d, tSourceHost()))
}

// tSourceInitNoEmit tries to initialise with a host missing a callback.
func tSourceInitNoEmit(dir string) int {
	d := cstr(dir)
	defer C.free(unsafe.Pointer(d))
	h := tSourceHost()
	h.emit = nil
	return int(SourceManagerInit(d, h))
}

func tGoFree(r *C.char) string {
	defer SourceFree(r)
	return C.GoString(r)
}

// tCall runs an export that takes strings and returns JSON.
func tCall(fn func(a, b *C.char) *C.char, a, b string) string {
	ca, cb := cstr(a), cstr(b)
	defer C.free(unsafe.Pointer(ca))
	defer C.free(unsafe.Pointer(cb))
	return tGoFree(fn(ca, cb))
}

func tSourceAdd(typeID, values string) string { return tCall(SourceAdd, typeID, values) }
func tSourceList(id, p string) string         { return tCall(SourceList, id, p) }
func tSourceMkdir(id, p string) string        { return tCall(SourceMkdir, id, p) }
func tSourceDelete(id, p string) string       { return tCall(SourceDelete, id, p) }
func tSourceCacheStart(id, p string) string   { return tCall(SourceCacheStart, id, p) }
func tSourceCachedRanges(id, p string) string { return tCall(SourceCachedRanges, id, p) }
func tSourceUncache(id, p string) string      { return tCall(SourceUncache, id, p) }
func tSourceSetLast(id, p string) string      { return tCall(SourceSetLast, id, p) }
func tSourceRemove(id string) string {
	c := cstr(id)
	defer C.free(unsafe.Pointer(c))
	return tGoFree(SourceRemove(c))
}
func tSourceRows() string    { return tGoFree(SourceRows()) }
func tSourceBatches() string { return tGoFree(SourceBatches()) }
func tSourceLast() string    { return tGoFree(SourceLast()) }

func tSourceClearFinished() { SourceClearFinished() }

func tSourceCopyStart(items string) string {
	c := cstr(items)
	defer C.free(unsafe.Pointer(c))
	return tGoFree(SourceCopyStart(c))
}

func tSourceActions(id string) string {
	c := cstr(id)
	defer C.free(unsafe.Pointer(c))
	return tGoFree(SourceActions(c))
}

func tSourceRunAction(id, action, args string) string {
	a, b, c := cstr(id), cstr(action), cstr(args)
	defer C.free(unsafe.Pointer(a))
	defer C.free(unsafe.Pointer(b))
	defer C.free(unsafe.Pointer(c))
	return tGoFree(SourceRunAction(a, b, c))
}

func tSourceUnlock(id, root, password string, save bool) string {
	a, b, c := cstr(id), cstr(root), cstr(password)
	defer C.free(unsafe.Pointer(a))
	defer C.free(unsafe.Pointer(b))
	defer C.free(unsafe.Pointer(c))
	return tGoFree(SourceUnlock(a, b, c, boolToInt(save)))
}

func tSourcePrefetch(id, p string, head, tail int64) string {
	a, b := cstr(id), cstr(p)
	defer C.free(unsafe.Pointer(a))
	defer C.free(unsafe.Pointer(b))
	return tGoFree(SourcePrefetch(a, b, C.int64_t(head), C.int64_t(tail)))
}

func tSourceRestore() { SourceRestore() }

func tSourceConfigureCache(dir string, budget int64) string {
	c := cstr(dir)
	defer C.free(unsafe.Pointer(c))
	return tGoFree(SourceConfigureCache(c, C.int64_t(budget)))
}

func tSourceIsCached(id, p string) string { return tCall(SourceIsCached, id, p) }

func tSourceCanCache(id string) string {
	c := cstr(id)
	defer C.free(unsafe.Pointer(c))
	return tGoFree(SourceCanCache(c))
}

// tSourceCacheProgress returns the export's result and the counters.
func tSourceCacheProgress(job string) (rc int, done, total, retries int64) {
	c := cstr(job)
	defer C.free(unsafe.Pointer(c))
	var d, t, r C.int64_t
	rc = int(SourceCacheProgress(c, &d, &t, &r))
	return rc, int64(d), int64(t), int64(r)
}

func tSourceCacheCancel(job string) {
	c := cstr(job)
	defer C.free(unsafe.Pointer(c))
	SourceCacheCancel(c)
}

func tSourceFileSize(file int64) int64 { return int64(SourceFileSize(C.int64_t(file))) }

// tSourceOpen returns the handle (-1 on failure) and the error text.
func tSourceOpen(id, p string) (int64, string) {
	a, b := cstr(id), cstr(p)
	defer C.free(unsafe.Pointer(a))
	defer C.free(unsafe.Pointer(b))
	var errOut *C.char
	h := SourceOpen(a, b, &errOut)
	return int64(h), tGoFree(errOut)
}

func tSourceReadAt(file, off int64, n int) ([]byte, int64, string) {
	buf := make([]byte, n+1) // never empty, so &buf[0] is valid
	var errOut *C.char
	got := SourceReadAt(C.int64_t(file), C.int64_t(off), unsafe.Pointer(&buf[0]), C.int64_t(n), &errOut)
	if got < 0 {
		return nil, int64(got), tGoFree(errOut)
	}
	return buf[:got], int64(got), tGoFree(errOut)
}

func tSourceCloseFile(file int64) { SourceCloseFile(C.int64_t(file)) }

// tSourceCreate returns the writer handle (-1 on failure) and the error text.
func tSourceCreate(id, p string) (int64, string) {
	a, b := cstr(id), cstr(p)
	defer C.free(unsafe.Pointer(a))
	defer C.free(unsafe.Pointer(b))
	var errOut *C.char
	h := SourceCreate(a, b, &errOut)
	return int64(h), tGoFree(errOut)
}

func tSourceWrite(w int64, data []byte) (int64, string) {
	var errOut *C.char
	n := SourceWrite(C.int64_t(w), unsafe.Pointer(&data[0]), C.int64_t(len(data)), &errOut)
	return int64(n), tGoFree(errOut)
}

func tSourceCommit(w int64) string { return tGoFree(SourceCommit(C.int64_t(w))) }
func tSourceAbort(w int64)         { SourceAbort(C.int64_t(w)) }

// tSourceThumbnail returns the preview and the error text.
func tSourceThumbnail(id, p string, maxEdge int) ([]byte, string) {
	a, b := cstr(id), cstr(p)
	defer C.free(unsafe.Pointer(a))
	defer C.free(unsafe.Pointer(b))
	r := SourceThumbnail(a, b, C.int(maxEdge))
	defer GocryptfsFreeDecryptResult(r)
	if r.error != nil {
		return nil, C.GoString(r.error)
	}
	if r.size == 0 {
		return nil, ""
	}
	return C.GoBytes(r.data, C.int(r.size)), ""
}

// tSourceEveryExportBeforeInit calls every export that needs the Manager and
// returns the JSON and error strings it got.
func tSourceEveryExportBeforeInit() []string {
	x := cstr("x")
	defer C.free(unsafe.Pointer(x))
	var errOut *C.char
	var out []string
	add := func(r *C.char) { out = append(out, tGoFree(r)) }

	add(SourceTypes())
	add(SourceAdd(x, x))
	add(SourceRows())
	add(SourceRemove(x))
	add(SourceList(x, x))
	add(SourceUnlock(x, x, x, 0))
	add(SourceLock(x))
	add(SourceMkdir(x, x))
	add(SourceDelete(x, x))
	add(SourceRename(x, x, x))
	add(SourceCopyStart(x))
	add(SourceBatches())
	add(SourceRetryFailed(x))
	add(SourceCacheStart(x, x))
	add(SourceIsCached(x, x))
	add(SourceCanCache(x))
	add(SourceCachedRanges(x, x))
	add(SourceUncache(x, x))
	add(SourcePrefetch(x, x, 1, 1))
	add(SourceActions(x))
	add(SourceRunAction(x, x, x))
	add(SourceSetLast(x, x))
	add(SourceLast())
	if SourceOpen(x, x, &errOut) == -1 {
		add(errOut)
	}
	errOut = nil
	if SourceCreate(x, x, &errOut) == -1 {
		add(errOut)
	}
	r := SourceThumbnail(x, x, 64)
	if r.error != nil {
		out = append(out, C.GoString(r.error))
	}
	GocryptfsFreeDecryptResult(r)

	var d, t, re C.int64_t
	if SourceCacheProgress(x, &d, &t, &re) == -1 {
		out = append(out, "not initialised")
	}
	SourceCacheCancel(x)

	SourceRestore()
	SourceBatchCancel(x)
	SourceCancelAll()
	SourceClearFinished()
	SourceCloseFile(9)
	SourceAbort(9)
	SourceFree(nil)
	return out
}
