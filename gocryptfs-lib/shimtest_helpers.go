//go:build shimtest

// Test-only Go wrappers over the C exports. _test.go files cannot import "C",
// so the tests drive the shim through these; the shimtest build tag keeps
// them out of libgocryptfs.dylib.
package main

/*
#include <stdlib.h>
#include "shim.h"
*/
import "C"

import "unsafe"

func cstr(s string) *C.char { return C.CString(s) }

func tThumbCacheClear(dir string) int {
	d := cstr(dir)
	defer C.free(unsafe.Pointer(d))
	return int(GocryptfsThumbCacheClear(d))
}

func tThumbCacheSize(dir string) int64 {
	d := cstr(dir)
	defer C.free(unsafe.Pointer(d))
	return int64(GocryptfsThumbCacheSize(d))
}

func tNetworkCacheLimit(dir string, limit int64) int {
	d := cstr(dir)
	defer C.free(unsafe.Pointer(d))
	return int(GocryptfsNetworkCacheLimit(d, C.int64_t(limit)))
}

func tNetworkCacheSize(dir string) int64 {
	d := cstr(dir)
	defer C.free(unsafe.Pointer(d))
	return int64(GocryptfsNetworkCacheSize(d))
}

func tNetworkCacheClear(dir string) int {
	d := cstr(dir)
	defer C.free(unsafe.Pointer(d))
	return int(GocryptfsNetworkCacheClear(d))
}
