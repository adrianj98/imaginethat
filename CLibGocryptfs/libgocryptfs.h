#ifndef LIBGOCRYPTFS_H
#define LIBGOCRYPTFS_H

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct {
    void* data;
    int64_t size;
    char* error;
} DecryptResult;

// Frees a DecryptResult from any call below, zeroing its data first.
extern void GocryptfsFreeDecryptResult(DecryptResult result);

// The caches every source shares, as Settings shows them. Each is one folder,
// whichever source filled it. Return codes: 0 ok, -3 no folder given, -5
// storage error.
// Vault previews, each sealed with its vault's key (unreadable without the
// password): the "thumbnails" folder in SourceManagerInit's dir.
extern int GocryptfsThumbCacheClear(char* diskDir);
extern int64_t GocryptfsThumbCacheSize(char* diskDir);
// The network cache: ciphertext that Drive, servers and network folders have
// sent. Files kept for offline use are never evicted.
extern int GocryptfsNetworkCacheLimit(char* dir, int64_t limit);
extern int64_t GocryptfsNetworkCacheSize(char* dir);
extern int GocryptfsNetworkCacheClear(char* dir);

// --- Sources ------------------------------------------------------------------
//
// The one plumbing layer for every place files live: folders, Google Drive and
// imagethat-web servers, and the vaults inside them. Strings are UTF-8. Every
// char* returned here, and every *err set, is freed with SourceFree. A char*
// result is JSON: {"ok":...} on success, {"error":"<code>: <message>"} on
// failure, with the codes of core/errcode ("not_found:", "unsupported:" ...).
// An int64_t result is -1 on failure with *err set (err may be NULL). All calls
// are safe before SourceManagerInit and report an error.
//
// Threading: Go calls every host callback from a thread of its own, never the
// thread of the call that led to it. A call that may need a secret (SourceAdd,
// SourceList, SourceOpen, SourceUnlock and the calls that connect a source)
// blocks until secretGet returns, which may wait on Touch ID, so never make
// these calls on the main thread. emit and openURL do not block the caller.

// The app's side of the Manager; see the notes on each. ctx is passed back to
// every callback. Returned DecryptResults are freed by Go with
// GocryptfsFreeDecryptResult, so their data and error are malloc'd; a returned
// char* error (NULL on success) is malloc'd and freed by Go.
// secretGet: data and size hold the secret, size 0 means none is stored.
typedef DecryptResult (*SourceSecretGetFn)(void* ctx, const char* key);
typedef char* (*SourceSecretSetFn)(void* ctx, const char* key, const char* value);
typedef char* (*SourceSecretDeleteFn)(void* ctx, const char* key);
typedef void (*SourceOpenURLFn)(void* ctx, const char* url);
// eventJSON is a JSON-encoded event: {"Kind":"sidebar"|"copies"|"cache","SourceID":...,"Job":...,"Message":...}.
typedef void (*SourceEmitFn)(void* ctx, const char* eventJSON);
// JPEG preview of the file's bytes, longest edge at most maxEdge; size 0 for
// none. The bytes are valid only during the call. Never keep or write them.
typedef DecryptResult (*SourceDecodeImageFn)(void* ctx, const void* data, int64_t size,
                                             const char* ext, int maxEdge);
// As above for a video. file is read with SourceReadAt and SourceFileSize and
// is valid only during the call, so decoded frames never touch a file.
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

// dir holds the saved sources and sealed vault previews. Returns 0, -1 for an
// empty dir or a missing callback, -4 if already initialised, -5 if the saved
// sources cannot be read.
extern int SourceManagerInit(const char* dir, SourceHost host);
// The shared network cache. Call before SourceRestore. dir "" turns it off;
// budgetBytes <= 0 keeps the current budget.
extern char* SourceConfigureCache(const char* dir, int64_t budgetBytes);
// Check which saved sources are reachable; connects nothing.
extern void SourceRestore(void);
extern char* SourceTypes(void);
// valuesJSON is {"<field id>":"<value>"}. Returns the source's ID.
extern char* SourceAdd(const char* typeID, const char* valuesJSON);
extern char* SourceRows(void);
extern char* SourceRemove(const char* id);
// Entries of path, with folders that hold vaults marked VaultRoot.
extern char* SourceList(const char* id, const char* path);
extern int64_t SourceOpen(const char* id, const char* path, char** err);
// Reads up to n bytes; the count is short only at end of file.
extern int64_t SourceReadAt(int64_t file, int64_t off, void* buf, int64_t n, char** err);
extern int64_t SourceFileSize(int64_t file);
extern void SourceCloseFile(int64_t file);
// Unlock the vault at root in source id and return an ID for it, usable as a
// source ID. password "" uses the saved one. save=1 saves a good password.
extern char* SourceUnlock(const char* id, const char* root, const char* password, int save);
extern char* SourceLock(const char* id);
extern char* SourceMkdir(const char* id, const char* path);
extern char* SourceDelete(const char* id, const char* path);
extern char* SourceRename(const char* id, const char* from, const char* to);
// Streaming write. Nothing appears under path until SourceCommit; SourceAbort
// leaves any existing file as it was. Either one ends the writer. Calls on one
// writer run one at a time; SourceAbort stops a SourceWrite in flight.
extern int64_t SourceCreate(const char* id, const char* path, char** err);
extern int64_t SourceWrite(int64_t w, const void* buf, int64_t n, char** err);
extern char* SourceCommit(int64_t w);
extern void SourceAbort(int64_t w);
// A JPEG preview. size 0 with no error means the file has no preview. Free
// with GocryptfsFreeDecryptResult.
extern DecryptResult SourceThumbnail(const char* id, const char* path, int maxEdge);
// itemsJSON is [{"FromSource","FromPath","ToSource","ToPath"}]. FromSource may
// be "local": a file on this Mac, FromPath its absolute path without the
// leading slash. "local" is refused everywhere else. Returns the
// batch ID; progress arrives as "copies" events and from SourceBatches.
extern char* SourceCopyStart(const char* itemsJSON);
extern char* SourceBatches(void);
extern void SourceBatchCancel(const char* id);
extern void SourceCancelAll(void);
// Forgets the finished batches.
extern void SourceClearFinished(void);
extern char* SourceRetryFailed(const char* id);
// Offline files; "unsupported:" when the source cannot keep any. SourceCanCache
// is false for such a source and for a vault on a local folder, whose files are
// already local. SourceCacheStart returns a job ID at once. SourceCacheProgress
// is 0 with the counters filled, or -1 once the job has ended or if there is no
// such job. A "cache" event with Job the ID, and Message any error ("" on
// success), says when it ends. Removing the source or locking the vault cancels
// its jobs. SourceCachedRanges is [[start,end],...] as fractions.
extern char* SourceCacheStart(const char* id, const char* path);
extern int SourceCacheProgress(const char* job, int64_t* done, int64_t* total, int64_t* retries);
extern void SourceCacheCancel(const char* job);
extern char* SourceIsCached(const char* id, const char* path);
extern char* SourceCanCache(const char* id);
extern char* SourceCachedRanges(const char* id, const char* path);
extern char* SourceUncache(const char* id, const char* path);
extern char* SourcePrefetch(const char* id, const char* path, int64_t head, int64_t tail);
// The source's own buttons; [] when it has none.
extern char* SourceActions(const char* id);
extern char* SourceRunAction(const char* id, const char* action, const char* argsJSON);
extern char* SourceSetLast(const char* id, const char* path);
// {"id","path"}, both "" when there is no saved location.
extern char* SourceLast(void);
extern void SourceFree(char* s);

// --- Cameras (core/camera/insta360) ------------------------------------------
//
// The app owns the Bluetooth connections; Go decides everything said over
// them. link is the app's own handle for one connection. chr is a
// characteristic UUID from CameraLinkSpec. A returned char* error is malloc'd
// by the app and freed by Go. char* results are {"ok":...} or
// {"error":"<code>: ..."} and are freed with SourceFree. Error codes:
// bluetooth_off, no_route, wifi_not_joined, timeout, unreachable, rejected,
// not_allowed, not_found, busy (a shutter press is still unanswered).

typedef char* (*CameraLinkWriteFn)(void* ctx, int64_t link, const char* chr, const void* data, int64_t size);
typedef DecryptResult (*CameraLinkReadFn)(void* ctx, int64_t link, const char* chr);
typedef void (*CameraLinkCloseFn)(void* ctx, int64_t link);

typedef struct {
    void* ctx;
    CameraLinkWriteFn write;
    CameraLinkReadFn read;
    CameraLinkCloseFn close;
    SourceEmitFn emit; // {"kind":"status","id":...}
} CameraHost;

// bluetooth is 0 when Bluetooth control is switched off. 0 on success.
extern int CameraInit(CameraHost host, int bluetooth);
// {"namePrefix","service","write","notify","batteryService","batteryLevel"}
extern char* CameraLinkSpec(void);
// After connecting and subscribing to notify. Returns the camera's ID.
extern char* CameraAttach(const char* name, int64_t link);
// One notification; data is valid only during the call.
extern void CameraDeliver(const char* id, const char* chr, const void* data, int64_t size);
extern void CameraDetached(const char* id, const char* reason);
extern char* CameraList(void);
extern char* CameraStatus(const char* id);
// action is "photo", "start" or "stop". Blocks until the camera answers.
extern char* CameraShutter(const char* id, const char* action);
extern char* CameraSettings(const char* id);
extern char* CameraSet(const char* id, const char* key, const char* value);
extern char* CameraWiFiOn(const char* id);
extern char* CameraPreviewStart(const char* id);
extern void CameraPreviewStop(const char* id);
// The latest preview JPEG; size 0 when there is none yet.
extern DecryptResult CameraPreviewFrame(const char* id);
extern void CameraSetBluetooth(int on);
// Check the camera's Wi-Fi every few seconds while on; on while a panel shows.
extern void CameraWatchWiFi(int on);

#endif
