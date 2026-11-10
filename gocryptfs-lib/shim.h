/* Types shared by main.go and the shimtest helpers. cgo gives every file its
   own preamble, so the typedefs live here and both files include this header;
   identical typedef names then resolve to the same Go types. */
#ifndef GOCRYPTFS_SHIM_H
#define GOCRYPTFS_SHIM_H
#include <stdlib.h>
#include <stdint.h>
#include <string.h>

typedef struct {
    char* name;
    int is_dir;
    int64_t size;
} DirEntry;

typedef struct {
    DirEntry* entries;
    int count;
    char* error;
} ListResult;

typedef struct {
    void* data;
    int64_t size;
    char* error;
} DecryptResult;

// VFS callbacks — the host provides these for vaults whose ciphertext has no
// local path (Google Drive). All paths are vault-relative cipher paths.

// Read bytes from an encrypted file. Returns bytes actually read, or -1 on error.
typedef int64_t (*VFSReadAtFn)(void* ctx, const char* path, int64_t offset, int64_t length,
                               uint8_t* buf, int64_t bufSize);
// Return the cipher file size in bytes, or -1 on error.
typedef int64_t (*VFSFileSizeFn)(void* ctx, const char* path);
// List a cipher directory. Returns a ListResult with encrypted entry names.
// The caller (Go) frees the result with GocryptfsFreeListResult.
typedef ListResult (*VFSListDirFn)(void* ctx, const char* path);

// The app's side of the source Manager. Each function takes the host's ctx.
// Returned DecryptResults are freed by Go with GocryptfsFreeDecryptResult, so
// the host allocates their data and error with malloc; a returned char* error
// (NULL on success) is malloc'd too and freed by Go.

// Fetch a secret: data and size hold its bytes, size 0 means none is stored.
typedef DecryptResult (*SourceSecretGetFn)(void* ctx, const char* key);
typedef char* (*SourceSecretSetFn)(void* ctx, const char* key, const char* value);
typedef char* (*SourceSecretDeleteFn)(void* ctx, const char* key);
typedef void (*SourceOpenURLFn)(void* ctx, const char* url);
// eventJSON is a JSON-encoded source.Event.
typedef void (*SourceEmitFn)(void* ctx, const char* eventJSON);
// Render a JPEG preview of the file's bytes, longest edge at most maxEdge. The
// bytes are valid only during the call and must not be kept or written out.
// size 0 means no preview.
typedef DecryptResult (*SourceDecodeImageFn)(void* ctx, const void* data, int64_t size,
                                             const char* ext, int maxEdge);
// As SourceDecodeImageFn for a video. file is read with SourceReadAt and
// SourceFileSize, and is valid only during the call.
typedef DecryptResult (*SourceDecodeVideoFn)(void* ctx, int64_t file, const char* ext, int maxEdge);

typedef struct {
    void* ctx;
    SourceSecretGetFn secretGet;
    SourceSecretSetFn secretSet;
    SourceSecretDeleteFn secretDelete;
    SourceOpenURLFn openURL;
    SourceEmitFn emit;
    SourceDecodeImageFn decodeImage;
    SourceDecodeVideoFn decodeVideo;
} SourceHost;

// CGo cannot call function pointers directly; these thin wrappers do it for us.
static inline int64_t call_VFSReadAtFn(VFSReadAtFn fn, void* ctx, const char* path,
                                        int64_t offset, int64_t length,
                                        uint8_t* buf, int64_t bufSize) {
    return fn(ctx, path, offset, length, buf, bufSize);
}
static inline int64_t call_VFSFileSizeFn(VFSFileSizeFn fn, void* ctx, const char* path) {
    return fn(ctx, path);
}
static inline ListResult call_VFSListDirFn(VFSListDirFn fn, void* ctx, const char* path) {
    return fn(ctx, path);
}

static inline DecryptResult call_SourceSecretGetFn(SourceSecretGetFn fn, void* ctx, const char* key) {
    return fn(ctx, key);
}
static inline char* call_SourceSecretSetFn(SourceSecretSetFn fn, void* ctx, const char* key, const char* value) {
    return fn(ctx, key, value);
}
static inline char* call_SourceSecretDeleteFn(SourceSecretDeleteFn fn, void* ctx, const char* key) {
    return fn(ctx, key);
}
static inline void call_SourceOpenURLFn(SourceOpenURLFn fn, void* ctx, const char* url) {
    fn(ctx, url);
}
static inline void call_SourceEmitFn(SourceEmitFn fn, void* ctx, const char* eventJSON) {
    fn(ctx, eventJSON);
}
static inline DecryptResult call_SourceDecodeImageFn(SourceDecodeImageFn fn, void* ctx, const void* data,
                                                     int64_t size, const char* ext, int maxEdge) {
    return fn(ctx, data, size, ext, maxEdge);
}
static inline DecryptResult call_SourceDecodeVideoFn(SourceDecodeVideoFn fn, void* ctx, int64_t file,
                                                     const char* ext, int maxEdge) {
    return fn(ctx, file, ext, maxEdge);
}

#endif
