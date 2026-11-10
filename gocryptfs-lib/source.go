package main

/*
#include "shim.h"
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
	"sync/atomic"
	"unsafe"

	"github.com/adrianm/imagethat/core/cache"
	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/source"
	sourcedrive "github.com/adrianm/imagethat/core/source/drive"
	"github.com/adrianm/imagethat/core/source/folder"
	sourceserver "github.com/adrianm/imagethat/core/source/server"
	"github.com/adrianm/imagethat/core/thumb"
	"github.com/adrianm/imagethat/core/vault"
)

// --- Sources ----------------------------------------------------------------
//
// The exports prefixed Source are the app's one way to reach files: they put
// source.Manager behind integer handles and JSON. A char* result is
// {"ok":...} or {"error":"<code>: <message>"}; see CLibGocryptfs/libgocryptfs.h.

var (
	bridge atomic.Pointer[source.Manager]

	sourceFiles   handles[thumb.File]
	sourceWriters handles[*bridgeWriter]

	errNoManager = errors.New("source: manager not initialised")
)

// abortableWriter is the writer SourceCreate requires. Only one that can be
// cancelled qualifies, because SourceAbort must never commit a partial file.
type abortableWriter interface {
	io.WriteCloser
	source.Aborter
}

// bridgeWriter makes one writer safe for the app to call from two threads. The
// mutex keeps calls into the writer one at a time, as Drive's upload needs, and
// SourceAbort cancels ctx first so a Write in flight returns promptly.
type bridgeWriter struct {
	abortableWriter
	cancel context.CancelFunc

	mu    sync.Mutex
	ended bool
}

// --- Calling the app ----------------------------------------------------------

// onOwnThread runs f, a call into the app, off the calling goroutine's thread.
// A goroutine that came in through an export is tied to the app's thread, so
// without this a callback would run on whatever thread made the call: the main
// thread, if that is what called, where a callback that waits on the main
// thread (a Touch ID reply, say) could never finish.
func onOwnThread(f func()) {
	done := make(chan struct{})
	go func() {
		defer close(done)
		f()
	}()
	<-done
}

// cHost is the app's callbacks as a source.Host and a thumb.Decoder.
type cHost struct {
	c C.SourceHost
}

// hostErr reads and frees an error string returned by the app.
func hostErr(e *C.char) error {
	if e == nil {
		return nil
	}
	defer C.free(unsafe.Pointer(e))
	return errors.New(C.GoString(e))
}

func (h *cHost) SecretGet(key string) (string, error) {
	var r C.DecryptResult
	onOwnThread(func() {
		k := C.CString(key)
		defer C.free(unsafe.Pointer(k))
		r = C.call_SourceSecretGetFn(h.c.secretGet, h.c.ctx, k)
	})
	defer GocryptfsFreeDecryptResult(r)
	if r.error != nil {
		return "", errors.New(C.GoString(r.error))
	}
	if r.data == nil || r.size <= 0 {
		return "", nil
	}
	return C.GoStringN((*C.char)(r.data), C.int(r.size)), nil
}

func (h *cHost) SecretSet(key, value string) error {
	var e *C.char
	onOwnThread(func() {
		k, v := C.CString(key), C.CString(value)
		defer C.free(unsafe.Pointer(k))
		defer C.free(unsafe.Pointer(v))
		defer C.memset(unsafe.Pointer(v), 0, C.size_t(len(value)))
		e = C.call_SourceSecretSetFn(h.c.secretSet, h.c.ctx, k, v)
	})
	return hostErr(e)
}

func (h *cHost) SecretDelete(key string) error {
	var e *C.char
	onOwnThread(func() {
		k := C.CString(key)
		defer C.free(unsafe.Pointer(k))
		e = C.call_SourceSecretDeleteFn(h.c.secretDelete, h.c.ctx, k)
	})
	return hostErr(e)
}

// OpenURL does not wait: the sign-in it starts finishes on its own.
func (h *cHost) OpenURL(url string) {
	go func() {
		u := C.CString(url)
		defer C.free(unsafe.Pointer(u))
		C.call_SourceOpenURLFn(h.c.openURL, h.c.ctx, u)
	}()
}

// Image renders a preview of decrypted bytes. data is passed by pointer for
// the length of the call, so the plaintext is not copied.
func (h *cHost) Image(data []byte, ext string, maxEdge int) ([]byte, error) {
	var r C.DecryptResult
	onOwnThread(func() {
		e := C.CString(ext)
		defer C.free(unsafe.Pointer(e))
		var p unsafe.Pointer
		if len(data) > 0 {
			p = unsafe.Pointer(&data[0])
		}
		r = C.call_SourceDecodeImageFn(h.c.decodeImage, h.c.ctx, p, C.int64_t(len(data)), e, C.int(maxEdge))
	})
	return decodedPreview(r)
}

// Video lends the file to the app as a handle for the length of the call, so
// the app reads decrypted frames through SourceReadAt and no file is written.
func (h *cHost) Video(f thumb.File, ext string, maxEdge int) ([]byte, error) {
	id := sourceFiles.add(borrowedFile{f})
	defer sourceFiles.take(id)
	var r C.DecryptResult
	onOwnThread(func() {
		e := C.CString(ext)
		defer C.free(unsafe.Pointer(e))
		r = C.call_SourceDecodeVideoFn(h.c.decodeVideo, h.c.ctx, C.int64_t(id), e, C.int(maxEdge))
	})
	return decodedPreview(r)
}

// borrowedFile is a file the caller of Video still owns.
type borrowedFile struct{ thumb.File }

func (borrowedFile) Close() error { return nil }

// decodedPreview reads and frees a decoder's result.
func decodedPreview(r C.DecryptResult) ([]byte, error) {
	defer GocryptfsFreeDecryptResult(r)
	if r.error != nil {
		return nil, errors.New(C.GoString(r.error))
	}
	if r.data == nil || r.size <= 0 {
		return nil, thumb.ErrNoPreview
	}
	return C.GoBytes(r.data, C.int(r.size)), nil
}

// eventQueue delivers events to the app in order on a goroutine of its own, so
// the code that raises one never waits for the app to handle it.
type eventQueue struct {
	host *cHost

	mu       sync.Mutex
	pending  []source.Event
	draining bool
}

func (q *eventQueue) push(e source.Event) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.pending = append(q.pending, e)
	if !q.draining {
		q.draining = true
		go q.drain()
	}
}

func (q *eventQueue) drain() {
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
		raw, err := json.Marshal(e)
		if err != nil {
			continue // a struct of strings always encodes
		}
		s := C.CString(string(raw))
		C.call_SourceEmitFn(q.host.c.emit, q.host.c.ctx, s)
		C.free(unsafe.Pointer(s))
	}
}

// --- Results --------------------------------------------------------------------

func resultJSON(v any, err error) *C.char {
	var r any = struct {
		OK any `json:"ok"`
	}{v}
	if err != nil {
		r = struct {
			Error string `json:"error"`
		}{errcode.Message(err)}
	}
	raw, merr := json.Marshal(r)
	if merr != nil {
		raw, _ = json.Marshal(struct {
			Error string `json:"error"`
		}{merr.Error()})
	}
	return C.CString(string(raw))
}

// withManager runs fn with the Manager and returns its result as JSON.
func withManager(fn func(m *source.Manager) (any, error)) *C.char {
	m := bridge.Load()
	if m == nil {
		return resultJSON(nil, errNoManager)
	}
	v, err := fn(m)
	return resultJSON(v, err)
}

// done is the result of an operation with nothing to return.
func done(err error) (any, error) { return true, err }

// orEmpty makes a nil slice encode as [] and not null.
func orEmpty[T any](s []T) []T {
	if s == nil {
		return []T{}
	}
	return s
}

// handleFail reports a failed handle call through *errOut.
func handleFail(errOut **C.char, err error) C.int64_t {
	if errOut != nil {
		*errOut = C.CString(errcode.Message(err))
	}
	return -1
}

func clearErr(errOut **C.char) {
	if errOut != nil {
		*errOut = nil
	}
}

func writerOf(m *source.Manager, id string) (source.Writer, error) {
	s, err := m.Open(context.Background(), id)
	if err != nil {
		return nil, err
	}
	w, ok := s.(source.Writer)
	if !ok {
		return nil, fmt.Errorf("source %s cannot be written: %w", id, vault.ErrReadOnlyBackend)
	}
	return w, nil
}

// --- Set-up -----------------------------------------------------------------------

// SourceManagerInit creates the Manager once, over the saved sources in dir.
//
//export SourceManagerInit
func SourceManagerInit(dir *C.char, host C.SourceHost) C.int {
	path := C.GoString(dir)
	if path == "" || host.secretGet == nil || host.secretSet == nil || host.secretDelete == nil ||
		host.openURL == nil || host.emit == nil || host.decodeImage == nil || host.decodeVideo == nil {
		return rcNoConfig
	}
	if bridge.Load() != nil {
		return rcExists
	}
	h := &cHost{c: host}
	m, err := source.NewManager(path, h, (&eventQueue{host: h}).push)
	if err != nil {
		return rcBackend
	}
	m.SetDecoder(h)
	if !bridge.CompareAndSwap(nil, m) {
		return rcExists
	}
	return rcOK
}

// SourceConfigureCache gives every source type the shared network cache in
// dir. The app calls it before SourceRestore.
//
//export SourceConfigureCache
func SourceConfigureCache(dir *C.char, budgetBytes C.int64_t) *C.char {
	var ranges *cache.Ranges
	if d := C.GoString(dir); d != "" {
		r, err := cache.SharedRanges(d, int64(budgetBytes))
		if err != nil {
			return resultJSON(nil, err)
		}
		ranges = r
	}
	folder.Default.Ranges = ranges
	sourcedrive.Default.Ranges = ranges
	sourceserver.Default.Ranges = ranges
	return resultJSON(done(nil))
}

//export SourceRestore
func SourceRestore() {
	if m := bridge.Load(); m != nil {
		m.Restore(context.Background())
	}
}

//export SourceTypes
func SourceTypes() *C.char {
	return withManager(func(m *source.Manager) (any, error) { return orEmpty(m.Types()), nil })
}

//export SourceAdd
func SourceAdd(typeID, valuesJSON *C.char) *C.char {
	t, raw := C.GoString(typeID), C.GoString(valuesJSON)
	return withManager(func(m *source.Manager) (any, error) {
		var values map[string]string
		if err := json.Unmarshal([]byte(raw), &values); err != nil {
			return nil, fmt.Errorf("source: bad values: %w", err)
		}
		return m.Add(context.Background(), t, values)
	})
}

//export SourceRows
func SourceRows() *C.char {
	return withManager(func(m *source.Manager) (any, error) { return m.Rows(), nil })
}

//export SourceRemove
func SourceRemove(id *C.char) *C.char {
	sid := C.GoString(id)
	return withManager(func(m *source.Manager) (any, error) {
		return done(m.Remove(context.Background(), sid))
	})
}

// --- Browsing and reading -------------------------------------------------------

//export SourceList
func SourceList(id, path *C.char) *C.char {
	sid, p := C.GoString(id), C.GoString(path)
	return withManager(func(m *source.Manager) (any, error) {
		entries, err := m.List(context.Background(), sid, p)
		return orEmpty(entries), err
	})
}

//export SourceOpen
func SourceOpen(id, path *C.char, errOut **C.char) C.int64_t {
	clearErr(errOut)
	m := bridge.Load()
	if m == nil {
		return handleFail(errOut, errNoManager)
	}
	s, err := m.Open(context.Background(), C.GoString(id))
	if err != nil {
		return handleFail(errOut, err)
	}
	f, err := s.Open(context.Background(), C.GoString(path))
	if err != nil {
		return handleFail(errOut, err)
	}
	return C.int64_t(sourceFiles.add(f))
}

// SourceReadAt reads straight into the caller's buffer, so no Go copy of the
// plaintext is left to wipe.
//
//export SourceReadAt
func SourceReadAt(file, off C.int64_t, buf unsafe.Pointer, n C.int64_t, errOut **C.char) C.int64_t {
	clearErr(errOut)
	f, ok := sourceFiles.get(C.int(file))
	if !ok {
		return handleFail(errOut, fmt.Errorf("source: no open file %d", int64(file)))
	}
	if off < 0 || n < 0 || (n > 0 && buf == nil) {
		return handleFail(errOut, fmt.Errorf("source: bad read at %d of %d bytes", int64(off), int64(n)))
	}
	if n == 0 {
		return 0
	}
	got, err := f.ReadAt(unsafe.Slice((*byte)(buf), int(n)), int64(off))
	if err != nil && !errors.Is(err, io.EOF) {
		return handleFail(errOut, err)
	}
	return C.int64_t(got)
}

//export SourceFileSize
func SourceFileSize(file C.int64_t) C.int64_t {
	f, ok := sourceFiles.get(C.int(file))
	if !ok {
		return -1
	}
	return C.int64_t(f.Size())
}

//export SourceCloseFile
func SourceCloseFile(file C.int64_t) {
	if f, ok := sourceFiles.take(C.int(file)); ok {
		f.Close()
	}
}

// SourceThumbnail is empty with no error when the file has no preview.
//
//export SourceThumbnail
func SourceThumbnail(id, path *C.char, maxEdge C.int) C.DecryptResult {
	m := bridge.Load()
	if m == nil {
		return C.DecryptResult{error: C.CString(errNoManager.Error())}
	}
	jpeg, err := m.Thumbnail(context.Background(), C.GoString(id), C.GoString(path), int(maxEdge))
	if errors.Is(err, thumb.ErrNoPreview) {
		return C.DecryptResult{size: 0}
	}
	if err != nil {
		return C.DecryptResult{error: C.CString(errcode.Message(err))}
	}
	// The thumbnail cache keeps its own sealed copy; the bytes handed to C are
	// the caller's to zero and free.
	return toCResult(append([]byte(nil), jpeg...))
}

// --- Vaults -----------------------------------------------------------------------

// SourceUnlock opens the vault at root in the source and returns its ID. An
// empty password means the saved one.
//
//export SourceUnlock
func SourceUnlock(id, root, password *C.char, save C.int) *C.char {
	sid, r, pw := C.GoString(id), C.GoString(root), C.GoString(password)
	return withManager(func(m *source.Manager) (any, error) {
		return m.UnlockVault(context.Background(), sid, r, pw, save != 0)
	})
}

//export SourceLock
func SourceLock(id *C.char) *C.char {
	sid := C.GoString(id)
	return withManager(func(m *source.Manager) (any, error) { return done(m.LockVault(sid)) })
}

// --- Changing files ---------------------------------------------------------------

//export SourceMkdir
func SourceMkdir(id, path *C.char) *C.char {
	sid, p := C.GoString(id), C.GoString(path)
	return withManager(func(m *source.Manager) (any, error) {
		w, err := writerOf(m, sid)
		if err != nil {
			return nil, err
		}
		return done(w.Mkdir(context.Background(), p))
	})
}

//export SourceDelete
func SourceDelete(id, path *C.char) *C.char {
	sid, p := C.GoString(id), C.GoString(path)
	return withManager(func(m *source.Manager) (any, error) {
		w, err := writerOf(m, sid)
		if err != nil {
			return nil, err
		}
		return done(w.Delete(context.Background(), p))
	})
}

//export SourceRename
func SourceRename(id, from, to *C.char) *C.char {
	sid, f, t := C.GoString(id), C.GoString(from), C.GoString(to)
	return withManager(func(m *source.Manager) (any, error) {
		w, err := writerOf(m, sid)
		if err != nil {
			return nil, err
		}
		return done(w.Rename(context.Background(), f, t))
	})
}

//export SourceCreate
func SourceCreate(id, path *C.char, errOut **C.char) C.int64_t {
	clearErr(errOut)
	m := bridge.Load()
	if m == nil {
		return handleFail(errOut, errNoManager)
	}
	sid := C.GoString(id)
	w, err := writerOf(m, sid)
	if err != nil {
		return handleFail(errOut, err)
	}
	// The context lasts as long as the writer: Drive's upload runs under it.
	ctx, cancel := context.WithCancel(context.Background())
	wc, err := w.Create(ctx, C.GoString(path))
	if err != nil {
		cancel()
		return handleFail(errOut, err)
	}
	aw, ok := wc.(abortableWriter)
	if !ok {
		// Close would commit an empty file, so this writer is dropped unclosed.
		cancel()
		return handleFail(errOut, fmt.Errorf("source %s cannot cancel a write: %w", sid, errors.ErrUnsupported))
	}
	return C.int64_t(sourceWriters.add(&bridgeWriter{abortableWriter: aw, cancel: cancel}))
}

//export SourceWrite
func SourceWrite(w C.int64_t, buf unsafe.Pointer, n C.int64_t, errOut **C.char) C.int64_t {
	clearErr(errOut)
	wr, ok := sourceWriters.get(C.int(w))
	if !ok {
		return handleFail(errOut, fmt.Errorf("source: no writer %d", int64(w)))
	}
	if n < 0 || (n > 0 && buf == nil) {
		return handleFail(errOut, fmt.Errorf("source: bad write of %d bytes", int64(n)))
	}
	if n == 0 {
		return 0
	}
	wr.mu.Lock()
	defer wr.mu.Unlock()
	if wr.ended {
		return handleFail(errOut, fmt.Errorf("source: no writer %d", int64(w)))
	}
	got, err := wr.Write(unsafe.Slice((*byte)(buf), int(n)))
	if err != nil {
		return handleFail(errOut, err)
	}
	return C.int64_t(got)
}

//export SourceCommit
func SourceCommit(w C.int64_t) *C.char {
	wr, ok := sourceWriters.take(C.int(w))
	if !ok {
		return resultJSON(nil, fmt.Errorf("source: no writer %d", int64(w)))
	}
	defer wr.cancel()
	wr.mu.Lock()
	defer wr.mu.Unlock()
	wr.ended = true
	return resultJSON(done(wr.Close()))
}

//export SourceAbort
func SourceAbort(w C.int64_t) {
	wr, ok := sourceWriters.take(C.int(w))
	if !ok {
		return
	}
	wr.cancel() // lets a Write in flight return, so the lock below is free soon
	wr.mu.Lock()
	defer wr.mu.Unlock()
	wr.ended = true
	wr.Abort()
}

// --- Copy batches ------------------------------------------------------------------

//export SourceCopyStart
func SourceCopyStart(itemsJSON *C.char) *C.char {
	raw := C.GoString(itemsJSON)
	return withManager(func(m *source.Manager) (any, error) {
		var items []source.CopyItem
		if err := json.Unmarshal([]byte(raw), &items); err != nil {
			return nil, fmt.Errorf("source: bad copy list: %w", err)
		}
		return m.StartCopy(items)
	})
}

//export SourceBatches
func SourceBatches() *C.char {
	return withManager(func(m *source.Manager) (any, error) { return m.Batches(), nil })
}

//export SourceBatchCancel
func SourceBatchCancel(id *C.char) {
	if m := bridge.Load(); m != nil {
		m.CancelBatch(C.GoString(id))
	}
}

//export SourceCancelAll
func SourceCancelAll() {
	if m := bridge.Load(); m != nil {
		m.CancelAll()
	}
}

// SourceClearFinished forgets the finished batches.
//
//export SourceClearFinished
func SourceClearFinished() {
	if m := bridge.Load(); m != nil {
		m.ClearFinished()
	}
}

//export SourceRetryFailed
func SourceRetryFailed(id *C.char) *C.char {
	sid := C.GoString(id)
	return withManager(func(m *source.Manager) (any, error) { return done(m.RetryFailed(sid)) })
}

// --- Offline files --------------------------------------------------------------------

// SourceCacheStart returns a job ID at once; SourceCacheProgress polls the job
// and a "cache" event, whose Message is any error, says when it ends.
//
//export SourceCacheStart
func SourceCacheStart(id, path *C.char) *C.char {
	sid, p := C.GoString(id), C.GoString(path)
	return withManager(func(m *source.Manager) (any, error) {
		return m.StartCache(context.Background(), sid, p)
	})
}

// SourceCacheProgress returns 0 and fills the counters, or -1 once the job has
// ended or if there is no such job.
//
//export SourceCacheProgress
func SourceCacheProgress(job *C.char, doneOut, totalOut, retriesOut *C.int64_t) C.int {
	m := bridge.Load()
	if m == nil {
		return rcNoConfig
	}
	d, t, r, ok := m.CacheProgress(C.GoString(job))
	if !ok {
		return rcNoConfig
	}
	*doneOut, *totalOut, *retriesOut = C.int64_t(d), C.int64_t(t), C.int64_t(r)
	return rcOK
}

//export SourceCacheCancel
func SourceCacheCancel(job *C.char) {
	if m := bridge.Load(); m != nil {
		m.CancelCache(C.GoString(job))
	}
}

//export SourceIsCached
func SourceIsCached(id, path *C.char) *C.char {
	sid, p := C.GoString(id), C.GoString(path)
	return withManager(func(m *source.Manager) (any, error) {
		c, err := m.Cacher(context.Background(), sid)
		if err != nil {
			return nil, err
		}
		return c.IsCached(p), nil
	})
}

//export SourceCanCache
func SourceCanCache(id *C.char) *C.char {
	sid := C.GoString(id)
	return withManager(func(m *source.Manager) (any, error) {
		return m.CanCache(context.Background(), sid)
	})
}

//export SourceCachedRanges
func SourceCachedRanges(id, path *C.char) *C.char {
	sid, p := C.GoString(id), C.GoString(path)
	return withManager(func(m *source.Manager) (any, error) {
		c, err := m.Cacher(context.Background(), sid)
		if err != nil {
			return nil, err
		}
		return orEmpty(c.CachedFractions(p)), nil
	})
}

//export SourceUncache
func SourceUncache(id, path *C.char) *C.char {
	sid, p := C.GoString(id), C.GoString(path)
	return withManager(func(m *source.Manager) (any, error) {
		c, err := m.Cacher(context.Background(), sid)
		if err != nil {
			return nil, err
		}
		return done(c.Uncache(p))
	})
}

// SourcePrefetch blocks until the head and tail of the file are cached.
//
//export SourcePrefetch
func SourcePrefetch(id, path *C.char, head, tail C.int64_t) *C.char {
	sid, p := C.GoString(id), C.GoString(path)
	return withManager(func(m *source.Manager) (any, error) {
		c, err := m.Cacher(context.Background(), sid)
		if err != nil {
			return nil, err
		}
		return done(c.Prefetch(context.Background(), p, int64(head), int64(tail)))
	})
}

// --- Actions and location -----------------------------------------------------------

//export SourceActions
func SourceActions(id *C.char) *C.char {
	sid := C.GoString(id)
	return withManager(func(m *source.Manager) (any, error) {
		s, err := m.Open(context.Background(), sid)
		if err != nil {
			return nil, err
		}
		a, ok := s.(source.Actions)
		if !ok {
			return []source.Action{}, nil
		}
		list, err := a.Actions(context.Background())
		return orEmpty(list), err
	})
}

//export SourceRunAction
func SourceRunAction(id, action, argsJSON *C.char) *C.char {
	sid, act, raw := C.GoString(id), C.GoString(action), C.GoString(argsJSON)
	return withManager(func(m *source.Manager) (any, error) {
		s, err := m.Open(context.Background(), sid)
		if err != nil {
			return nil, err
		}
		a, ok := s.(source.Actions)
		if !ok {
			return nil, fmt.Errorf("source %s has no actions: %w", sid, errors.ErrUnsupported)
		}
		var args map[string]string
		if raw != "" {
			if err := json.Unmarshal([]byte(raw), &args); err != nil {
				return nil, fmt.Errorf("source: bad action arguments: %w", err)
			}
		}
		return done(a.Run(context.Background(), act, args))
	})
}

//export SourceSetLast
func SourceSetLast(id, path *C.char) *C.char {
	sid, p := C.GoString(id), C.GoString(path)
	return withManager(func(m *source.Manager) (any, error) { return done(m.SetLast(sid, p)) })
}

//export SourceLast
func SourceLast() *C.char {
	return withManager(func(m *source.Manager) (any, error) {
		id, p := m.Last()
		return struct {
			ID   string `json:"id"`
			Path string `json:"path"`
		}{id, p}, nil
	})
}

//export SourceFree
func SourceFree(s *C.char) {
	C.free(unsafe.Pointer(s))
}
