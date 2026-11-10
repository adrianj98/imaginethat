// gocryptfs-lib is the C-callable shim the macOS app links. It is built with
// -buildmode=c-shared into libgocryptfs.dylib and exposes the Go source layer
// in github.com/adrianm/imagethat/core/source through the C API declared in
// CLibGocryptfs/libgocryptfs.h: the Source exports (source.go) and the cache
// exports Settings uses (shared.go).
//
// The shim owns no crypto and no I/O logic of its own. It keeps handle
// tables, converts between C and Go memory, and runs streaming writers.
//
// Plaintext never touches disk here: decrypted bytes are copied into C memory
// the caller frees (GocryptfsFreeDecryptResult zeroes them first), and the Go
// copies are wiped as soon as they have been handed over. Nothing is logged.
package main

/*
#include "shim.h"
*/
import "C"

import (
	"sync"
	"unsafe"
)

// Return codes of the int-returning exports; they are part of the C API.
const (
	rcOK       = 0
	rcNoConfig = -1 // also: invalid argument
	rcCrypto   = -3 // also: invalid path
	rcExists   = -4
	rcBackend  = -5
)

// handles holds open files and writers by ID.
type handles[T any] struct {
	mu   sync.Mutex
	m    map[int]T
	next int
}

func (h *handles[T]) add(v T) C.int {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.m == nil {
		h.m = make(map[int]T)
	}
	h.next++
	h.m[h.next] = v
	return C.int(h.next)
}

func (h *handles[T]) get(id C.int) (T, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	v, ok := h.m[int(id)]
	return v, ok
}

// take removes the handle and returns what it held.
func (h *handles[T]) take(id C.int) (T, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	v, ok := h.m[int(id)]
	delete(h.m, int(id))
	return v, ok
}

// --- Memory helpers --------------------------------------------------------------

// toCResult copies plaintext into C memory and wipes the Go copy.
func toCResult(b []byte) C.DecryptResult {
	defer wipe(b)
	if len(b) == 0 {
		return C.DecryptResult{size: 0}
	}
	cData := C.malloc(C.size_t(len(b)))
	if cData == nil {
		return C.DecryptResult{error: C.CString("malloc failed")}
	}
	C.memcpy(cData, unsafe.Pointer(&b[0]), C.size_t(len(b)))
	return C.DecryptResult{data: cData, size: C.int64_t(len(b))}
}

//export GocryptfsFreeDecryptResult
func GocryptfsFreeDecryptResult(result C.DecryptResult) {
	if result.data != nil {
		// Zero the memory before freeing
		C.memset(result.data, 0, C.size_t(result.size))
		C.free(result.data)
	}
	if result.error != nil {
		C.free(unsafe.Pointer(result.error))
	}
}

func boolToInt(b bool) C.int {
	if b {
		return 1
	}
	return 0
}

func wipe(b []byte) {
	for i := range b {
		b[i] = 0
	}
}

func main() {}
