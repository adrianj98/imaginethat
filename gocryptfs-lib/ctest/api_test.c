/*
 * End-to-end test of libgocryptfs through its public C header, the way the
 * macOS app uses it. It links the shared library built from gocryptfs-lib (a
 * cgo shim over core/source), so it catches a header that drifts from the
 * exports, a broken return-code contract, or a memory-ownership mistake that
 * the Go-side tests cannot see.
 *
 * Usage: api_test <vault dir> <password> <plain dir>
 * The vault must be a writable copy of core/vault/testdata/vault and the plain
 * dir is core/vault/testdata/plain/full, holding the fixture's known plaintext
 * (see run.sh).
 * Exits 0 when every check passes.
 */
#include <dirent.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "libgocryptfs.h"

static int failures = 0;
static int checks = 0;

#define CHECK(cond, ...)                                             \
    do {                                                             \
        checks++;                                                    \
        if (cond) {                                                  \
            printf("  PASS: " __VA_ARGS__);                          \
            printf("\n");                                            \
        } else {                                                     \
            failures++;                                              \
            printf("  FAIL: " __VA_ARGS__);                          \
            printf("\n");                                            \
        }                                                            \
    } while (0)

/* Deterministic filler for the data this test writes itself. */
static void pattern_bytes(uint64_t seed, size_t n, uint8_t *out) {
    uint64_t x = seed * 0x9E3779B97F4A7C15ULL + 1;
    for (size_t i = 0; i < n; i++) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        out[i] = (uint8_t)(x & 0xff);
    }
}

/* Returns 1 if any regular file under dir contains needle. */
static int dir_contains(const char *dir, const uint8_t *needle, size_t n) {
    DIR *d = opendir(dir);
    if (!d) return 0;
    struct dirent *e;
    int found = 0;
    while (!found && (e = readdir(d)) != NULL) {
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
        char path[4096];
        snprintf(path, sizeof path, "%s/%s", dir, e->d_name);
        struct stat st;
        if (stat(path, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            found = dir_contains(path, needle, n);
            continue;
        }
        FILE *f = fopen(path, "rb");
        if (!f) continue;
        uint8_t *buf = malloc(st.st_size + 1);
        size_t len = fread(buf, 1, st.st_size, f);
        fclose(f);
        if (len >= n && memmem(buf, len, needle, n) != NULL) found = 1;
        free(buf);
    }
    closedir(d);
    return found;
}

/* Reads dir/name whole; returns its length and sets *out (caller frees). */
static size_t read_file(const char *dir, const char *name, uint8_t **out) {
    char path[4096];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    struct stat st;
    if (stat(path, &st) != 0) { fclose(f); return 0; }
    *out = malloc(st.st_size + 1);
    size_t n = fread(*out, 1, st.st_size, f);
    fclose(f);
    return n;
}

/* A stub app for the source Manager: one saved secret, and it notes whether
   any callback ran on the thread that called the library. */
static pthread_t caller_thread;
static atomic_int on_caller_thread;
static atomic_int secret_sets;
static atomic_int secret_gets;
static atomic_int events;
static pthread_mutex_t secret_mu = PTHREAD_MUTEX_INITIALIZER;
static char *saved_secret;

static void note_thread(void) {
    if (pthread_equal(pthread_self(), caller_thread)) atomic_fetch_add(&on_caller_thread, 1);
}

static DecryptResult host_secret_get(void *ctx, const char *key) {
    (void)ctx;
    (void)key;
    note_thread();
    atomic_fetch_add(&secret_gets, 1);
    DecryptResult r = {0};
    pthread_mutex_lock(&secret_mu);
    if (saved_secret) {
        r.size = (int64_t)strlen(saved_secret);
        r.data = malloc((size_t)r.size);
        memcpy(r.data, saved_secret, (size_t)r.size);
    }
    pthread_mutex_unlock(&secret_mu);
    return r;
}

static char *host_secret_set(void *ctx, const char *key, const char *value) {
    (void)ctx;
    (void)key;
    note_thread();
    atomic_fetch_add(&secret_sets, 1);
    pthread_mutex_lock(&secret_mu);
    free(saved_secret);
    saved_secret = strdup(value);
    pthread_mutex_unlock(&secret_mu);
    return NULL;
}

static char *host_secret_delete(void *ctx, const char *key) {
    (void)ctx;
    (void)key;
    note_thread();
    return NULL;
}

static void host_open_url(void *ctx, const char *url) {
    (void)ctx;
    (void)url;
    note_thread();
}

static void host_emit(void *ctx, const char *event) {
    (void)ctx;
    note_thread();
    if (strstr(event, "\"Kind\":\"sidebar\"")) atomic_fetch_add(&events, 1);
}

static DecryptResult host_decode_image(void *ctx, const void *data, int64_t size, const char *ext, int max_edge) {
    (void)ctx;
    (void)data;
    (void)size;
    (void)ext;
    (void)max_edge;
    note_thread();
    return (DecryptResult){0};
}

static DecryptResult host_decode_video(void *ctx, int64_t file, const char *ext, int max_edge) {
    (void)ctx;
    (void)file;
    (void)ext;
    (void)max_edge;
    note_thread();
    return (DecryptResult){0};
}

/* Copies the string in {"ok":"..."} into out; returns 0 when r is anything else. */
static int ok_string(const char *r, char *out, size_t cap) {
    const char *prefix = "{\"ok\":\"";
    size_t plen = strlen(prefix);
    if (!r || strncmp(r, prefix, plen) != 0) return 0;
    const char *end = strchr(r + plen, '"');
    if (!end || (size_t)(end - (r + plen)) >= cap) return 0;
    memcpy(out, r + plen, (size_t)(end - (r + plen)));
    out[end - (r + plen)] = 0;
    return 1;
}

/* Frees a JSON result after checking it; returns whether it was {"ok":...}. */
static int ok_free(char *r) {
    int ok = r && strncmp(r, "{\"ok\":", 6) == 0;
    SourceFree(r);
    return ok;
}

/* Whether the JSON result contains needle. Frees it. */
static int contains_free(char *r, const char *needle) {
    int found = r && strstr(r, needle) != NULL;
    SourceFree(r);
    return found;
}

static int wait_for(atomic_int *counter, int at_least) {
    for (int i = 0; i < 500; i++) {
        if (atomic_load(counter) >= at_least) return 1;
        usleep(10000);
    }
    return 0;
}

static void test_sources(const char *vault, const char *password, const uint8_t *want_photo, size_t want_photo_len) {
    printf("--- sources ---\n");
    caller_thread = pthread_self();

    /* Before init every call reports an error instead of crashing. */
    CHECK(contains_free(SourceRows(), "\"error\":"), "SourceRows before init is an error");
    char *early = NULL;
    CHECK(SourceOpen("x", "y", &early) == -1 && early != NULL, "SourceOpen before init is an error");
    SourceFree(early);
    DecryptResult th0 = SourceThumbnail("x", "y", 64);
    CHECK(th0.error != NULL, "SourceThumbnail before init is an error");
    GocryptfsFreeDecryptResult(th0);
    SourceCancelAll();
    SourceClearFinished();

    char config_dir[] = "/tmp/imagethat-ctest-sources.XXXXXX";
    CHECK(mkdtemp(config_dir) != NULL, "temp source config dir");
    SourceHost host = {NULL, host_secret_get, host_secret_set, host_secret_delete,
                       host_open_url, host_emit, host_decode_image, host_decode_video};
    CHECK(SourceManagerInit(config_dir, host) == 0, "SourceManagerInit");
    CHECK(SourceManagerInit(config_dir, host) == -4, "second SourceManagerInit is refused");
    char cache_dir[] = "/tmp/imagethat-ctest-sourcecache.XXXXXX";
    CHECK(mkdtemp(cache_dir) != NULL, "temp source cache dir");
    CHECK(ok_free(SourceConfigureCache(cache_dir, 0)), "SourceConfigureCache");
    SourceRestore();
    CHECK(contains_free(SourceTypes(), "\"folder\""), "SourceTypes lists the folder type");

    /* The folder holding the vault, so the listing can mark it. */
    char parent[4096];
    snprintf(parent, sizeof parent, "%s", vault);
    char *slash = strrchr(parent, '/');
    CHECK(slash != NULL, "vault has a parent folder");
    *slash = 0;
    char values[4200];
    snprintf(values, sizeof values, "{\"path\":\"%s\"}", parent);

    char sid[128] = {0};
    char *added = SourceAdd("folder", values);
    CHECK(ok_string(added, sid, sizeof sid), "SourceAdd returns an ID (%s)", added ? added : "NULL");
    SourceFree(added);
    CHECK(wait_for(&events, 1), "a sidebar event arrives");

    char *listed = SourceList(sid, "");
    CHECK(listed && strstr(listed, "\"Name\":\"vault\"") && strstr(listed, "\"VaultRoot\":true"),
          "SourceList marks the vault folder (%s)", listed ? listed : "NULL");
    SourceFree(listed);
    CHECK(contains_free(SourceList("nope", ""), "\"error\":"), "SourceList on an unknown ID is an error");

    CHECK(contains_free(SourceUnlock(sid, "vault", "wrong", 0), "wrong_password:"),
          "SourceUnlock with a bad password reports wrong_password");
    char vid[128] = {0};
    char *unlocked = SourceUnlock(sid, "vault", password, 1);
    CHECK(ok_string(unlocked, vid, sizeof vid), "SourceUnlock returns a vault ID (%s)", unlocked ? unlocked : "NULL");
    SourceFree(unlocked);
    CHECK(atomic_load(&secret_sets) == 1, "SourceUnlock with save stores the password");
    CHECK(ok_free(SourceLock(vid)), "SourceLock");
    int gets_before = atomic_load(&secret_gets);
    unlocked = SourceUnlock(sid, "vault", "", 0);
    CHECK(ok_string(unlocked, vid, sizeof vid) && atomic_load(&secret_gets) > gets_before,
          "SourceUnlock with an empty password uses the saved one");
    SourceFree(unlocked);

    char *err = NULL;
    int64_t file = SourceOpen(vid, "photo.jpg", &err);
    CHECK(file > 0 && err == NULL, "SourceOpen(photo.jpg)");
    CHECK(SourceFileSize(file) == (int64_t)want_photo_len, "SourceFileSize matches the plaintext");
    uint8_t *ranged = malloc(want_photo_len);
    int64_t off = 0;
    while (off < (int64_t)want_photo_len) {
        int64_t want = (int64_t)want_photo_len - off < 4097 ? (int64_t)want_photo_len - off : 4097;
        int64_t got = SourceReadAt(file, off, ranged + off, want, &err);
        if (got <= 0) break;
        off += got;
    }
    CHECK(off == (int64_t)want_photo_len && memcmp(ranged, want_photo, want_photo_len) == 0,
          "SourceReadAt in 4097-byte chunks reassembles photo.jpg");
    free(ranged);
    uint8_t byte;
    CHECK(SourceReadAt(file, (int64_t)want_photo_len, &byte, 1, &err) == 0 && err == NULL, "SourceReadAt at the end reads nothing");
    SourceCloseFile(file);
    CHECK(SourceFileSize(file) == -1, "a closed file handle is invalid");
    CHECK(SourceReadAt(file, 0, &byte, 1, &err) == -1 && err != NULL, "SourceReadAt on a closed handle is an error");
    SourceFree(err);
    err = NULL;

    DecryptResult th = SourceThumbnail(vid, "photo.jpg", 64);
    CHECK(th.error == NULL && th.size > 4 && ((uint8_t *)th.data)[0] == 0xFF && ((uint8_t *)th.data)[1] == 0xD8,
          "SourceThumbnail returns a JPEG (%lld bytes)", (long long)th.size);
    CHECK(!dir_contains(config_dir, th.data, 32), "stored previews hold no plaintext");
    GocryptfsFreeDecryptResult(th);
    char thumbs[4200];
    snprintf(thumbs, sizeof thumbs, "%s/thumbnails", config_dir);
    CHECK(GocryptfsThumbCacheSize(thumbs) > 0, "GocryptfsThumbCacheSize sees the stored preview");
    CHECK(GocryptfsThumbCacheClear(thumbs) == 0 && GocryptfsThumbCacheSize(thumbs) == 0,
          "GocryptfsThumbCacheClear empties the preview folder");
    CHECK(GocryptfsThumbCacheClear("") == -3, "GocryptfsThumbCacheClear with no folder returns -3");
    CHECK(GocryptfsNetworkCacheLimit(cache_dir, 1 << 20) == 0, "GocryptfsNetworkCacheLimit");
    CHECK(GocryptfsNetworkCacheSize(cache_dir) == 0, "GocryptfsNetworkCacheSize is 0 when nothing came over a network");
    CHECK(GocryptfsNetworkCacheClear(cache_dir) == 0, "GocryptfsNetworkCacheClear");

    uint8_t marker[8192];
    pattern_bytes(77, sizeof marker, marker);
    int64_t w = SourceCreate(vid, "written/abort.bin", &err);
    CHECK(w > 0 && err == NULL, "SourceCreate");
    CHECK(SourceWrite(w, marker, sizeof marker, &err) == (int64_t)sizeof marker, "SourceWrite");
    SourceAbort(w);
    CHECK(contains_free(SourceCommit(w), "\"error\":"), "an aborted writer is gone");
    CHECK(SourceOpen(vid, "written/abort.bin", &err) == -1 && err != NULL, "an aborted write leaves nothing");
    SourceFree(err);
    err = NULL;

    w = SourceCreate(vid, "written/file.bin", &err);
    CHECK(w > 0 && SourceWrite(w, marker, sizeof marker, &err) == (int64_t)sizeof marker, "second SourceCreate and SourceWrite");
    CHECK(ok_free(SourceCommit(w)), "SourceCommit");
    file = SourceOpen(vid, "written/file.bin", &err);
    CHECK(file > 0 && SourceFileSize(file) == (int64_t)sizeof marker, "committed file has its size");
    SourceCloseFile(file);
    CHECK(!dir_contains(vault, marker + 2000, 64), "written plaintext is not on disk");
    CHECK(ok_free(SourceRename(vid, "written/file.bin", "written/moved.bin")), "SourceRename");
    CHECK(ok_free(SourceMkdir(vid, "written/sub")), "SourceMkdir");
    CHECK(ok_free(SourceDelete(vid, "written")), "SourceDelete");
    CHECK(contains_free(SourceCacheStart(sid, "vault"), "unsupported:"), "SourceCacheStart on a folder is unsupported");
    CHECK(contains_free(SourceCanCache(vid), "{\"ok\":false}"), "SourceCanCache is false for a vault on a local folder");
    CHECK(contains_free(SourceIsCached(sid, "vault"), "unsupported:"), "SourceIsCached on a folder is unsupported");
    int64_t cd, ct, cr;
    CHECK(SourceCacheProgress("nope", &cd, &ct, &cr) == -1, "SourceCacheProgress on an unknown job is -1");
    SourceCacheCancel("nope");

    CHECK(contains_free(SourceActions(sid), "{\"ok\":[]}"), "SourceActions is empty for a folder");
    CHECK(ok_free(SourceSetLast(sid, "vault")), "SourceSetLast");
    CHECK(contains_free(SourceLast(), sid), "SourceLast returns the location");
    CHECK(contains_free(SourceRows(), "\"SourceID\":"), "SourceRows lists the source");
    CHECK(ok_free(SourceRemove(sid)), "SourceRemove");
    CHECK(contains_free(SourceRows(), "{\"ok\":[]}"), "SourceRows is empty after remove");

    CHECK(atomic_load(&on_caller_thread) == 0, "no callback ran on the calling thread");
    CHECK(!dir_contains(vault, want_photo + 1000, 64), "no plaintext in the vault folder after the source tests");
    CHECK(!dir_contains(config_dir, want_photo + 1000, 64), "no plaintext in the config folder after the source tests");
}

static char *cam_write(void *ctx, int64_t link, const char *chr, const void *data, int64_t size) {
    (void)ctx; (void)link; (void)chr; (void)data; (void)size;
    return NULL;
}
static DecryptResult cam_read(void *ctx, int64_t link, const char *chr) {
    (void)ctx; (void)link; (void)chr;
    DecryptResult r = {0};
    return r;
}
static void cam_close(void *ctx, int64_t link) { (void)ctx; (void)link; }
static void cam_emit(void *ctx, const char *event) { (void)ctx; (void)event; }

static void test_cameras(void) {
    printf("--- cameras ---\n");
    CHECK(contains_free(CameraList(), "\"error\":"), "CameraList before init is an error");
    CameraHost host = {0};
    CHECK(CameraInit(host, 1) != 0, "CameraInit without callbacks is refused");
    host.write = cam_write; host.read = cam_read; host.close = cam_close; host.emit = cam_emit;
    CHECK(CameraInit(host, 0) == 0, "CameraInit");
    CHECK(contains_free(CameraLinkSpec(), "\"service\":\"be80\""), "CameraLinkSpec names the X5 service");
    CHECK(contains_free(CameraList(), "{\"ok\":[]}"), "CameraList is empty");
    CHECK(contains_free(CameraAttach("X5 TEST", 1), "bluetooth_off:"), "CameraAttach with Bluetooth off is refused");
    DecryptResult f = CameraPreviewFrame("X5 TEST");
    CHECK(f.size == 0 && f.error == NULL, "CameraPreviewFrame with no preview is empty");
    GocryptfsFreeDecryptResult(f);
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "usage: %s <vault dir> <password> <plain dir>\n", argv[0]);
        return 2;
    }
    const char *vault = argv[1];
    const char *password = argv[2];
    const char *plain = argv[3];

    /* photo.jpg's plaintext is committed next to the vault, so this checks the
       decryption against bytes written by the real gocryptfs binary. */
    uint8_t *want_photo = NULL;
    size_t want_photo_len = read_file(plain, "photo.jpg", &want_photo);
    CHECK(want_photo_len > 0, "fixture plaintext photo.jpg readable (%zu bytes)", want_photo_len);
    if (want_photo_len == 0) return 1;

    test_sources(vault, password, want_photo, want_photo_len);
    test_cameras();

    free(want_photo);
    printf("\n%d checks, %d failed\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
