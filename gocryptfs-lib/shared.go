package main

/*
#include "shim.h"
*/
import "C"

import "github.com/adrianm/imagethat/core/cache"

// --- Caches every source shares ----------------------------------------------------
//
// Settings shows the size of the preview and network caches, clears them and
// sets the network cache's limit. Each is one folder, whichever source filled it.

// GocryptfsThumbCacheClear deletes every preview stored under diskDir, for
// every vault. Entries are sealed per vault, so this is the only way to free
// the space of a vault whose password is gone.
//
//export GocryptfsThumbCacheClear
func GocryptfsThumbCacheClear(diskDir *C.char) C.int {
	dir := C.GoString(diskDir)
	if dir == "" {
		return rcCrypto
	}
	if err := cache.SharedThumbDisk(dir, 0).Clear(); err != nil {
		return rcBackend
	}
	return rcOK
}

// GocryptfsThumbCacheSize returns the bytes stored under diskDir.
//
//export GocryptfsThumbCacheSize
func GocryptfsThumbCacheSize(diskDir *C.char) C.int64_t {
	dir := C.GoString(diskDir)
	if dir == "" {
		return 0
	}
	return C.int64_t(cache.SharedThumbDisk(dir, 0).Size())
}

// GocryptfsNetworkCacheLimit sets the network cache's size limit. Files kept
// for offline use are never evicted.
//
//export GocryptfsNetworkCacheLimit
func GocryptfsNetworkCacheLimit(dir *C.char, limit C.int64_t) C.int {
	r, err := cache.SharedRanges(C.GoString(dir), int64(limit))
	if err != nil {
		return rcBackend
	}
	r.SetBudget(int64(limit))
	return rcOK
}

//export GocryptfsNetworkCacheSize
func GocryptfsNetworkCacheSize(dir *C.char) C.int64_t {
	r, err := cache.SharedRanges(C.GoString(dir), 0)
	if err != nil {
		return 0
	}
	return C.int64_t(r.Size())
}

//export GocryptfsNetworkCacheClear
func GocryptfsNetworkCacheClear(dir *C.char) C.int {
	r, err := cache.SharedRanges(C.GoString(dir), 0)
	if err != nil {
		return rcBackend
	}
	if err := r.Clear(); err != nil {
		return rcBackend
	}
	return rcOK
}
