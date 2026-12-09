#define __STDC_WANT_LIB_EXT1__ 1
#include "sdbridge.h"

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The declarations of the pinned stable-diffusion.cpp commit
// (Scripts/build-sdlib.sh). Only the types are used; every function is looked
// up by name in the loaded library.
#include "stable-diffusion.h"

static struct {
    void* handle;
    const char* (*get_last_error)(void);
    sd_opt_t* (*ctx_opt_create)(void);
    sd_opt_t* (*img_gen_opt_create)(void);
    void (*opt_free)(sd_opt_t*);
    sd_status_t (*opt_set_int)(sd_opt_t*, const char*, int64_t);
    sd_status_t (*opt_set_float)(sd_opt_t*, const char*, double);
    sd_status_t (*opt_set_string)(sd_opt_t*, const char*, const char*);
    sd_status_t (*opt_set_tensors)(sd_opt_t*, const char*, const sd_tensor_t* const*, size_t);
    sd_tensor_t* (*tensor_create)(sd_tensor_type_t, size_t, const int64_t*, const void*, size_t);
    void (*tensor_free)(sd_tensor_t*);
    size_t (*tensor_rank)(const sd_tensor_t*);
    int64_t (*tensor_dim)(const sd_tensor_t*, size_t);
    size_t (*tensor_byte_size)(const sd_tensor_t*);
    const void* (*tensor_data)(const sd_tensor_t*);
    sd_status_t (*ctx_create)(const sd_opt_t*, sd_ctx_t**);
    void (*ctx_free)(sd_ctx_t*);
    sd_status_t (*ctx_set_file_access_callback)(sd_ctx_t*, sd_dgl_file_access_cb_t, void*);
    sd_status_t (*ctx_set_progress_callback)(sd_ctx_t*, sd_generation_progress_cb_t, void*,
                                             const sd_progress_options_t*);
    sd_status_t (*generate_image)(sd_ctx_t*, const sd_opt_t*, sd_result_t**);
    void (*cancel_generation)(sd_ctx_t*, enum sd_cancel_mode_t);
    size_t (*result_get_image_count)(const sd_result_t*);
    const sd_tensor_t* (*result_get_image)(const sd_result_t*, size_t);
    void (*result_free)(sd_result_t*);
    void (*set_log_callback)(sd_log_cb_t, void*, bool);
} sd;

static void fail(char* err, int errlen, const char* message) {
    if (err && errlen > 0) snprintf(err, (size_t)errlen, "%s", message ? message : "unknown error");
}

// The library's own diagnostic, or `fallback` when it has none.
static void fail_sd(char* err, int errlen, const char* fallback) {
    const char* last = sd.get_last_error ? sd.get_last_error() : NULL;
    fail(err, errlen, last && *last ? last : fallback);
}

// The library logs to the terminal by default; the app has none.
static void quiet_log(enum sd_log_level_t level, const char* text, void* data) {
    (void)level; (void)text; (void)data;
}

int sdb_loaded(void) { return sd.handle != NULL; }

int sdb_load(const char* path, char* err, int errlen) {
    if (sd.handle) return 0;
    void* h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        fail(err, errlen, dlerror());
        return -1;
    }
    const char* missing = NULL;
#define FIND(field, name)                                   \
    do {                                                    \
        *(void**)(&sd.field) = dlsym(h, name);              \
        if (!sd.field && !missing) missing = name;          \
    } while (0)
    FIND(get_last_error, "sd_get_last_error");
    FIND(ctx_opt_create, "sd_ctx_opt_create");
    FIND(img_gen_opt_create, "sd_img_gen_opt_create");
    FIND(opt_free, "sd_opt_free");
    FIND(opt_set_int, "sd_opt_set_int");
    FIND(opt_set_float, "sd_opt_set_float");
    FIND(opt_set_string, "sd_opt_set_string");
    FIND(opt_set_tensors, "sd_opt_set_tensors");
    FIND(tensor_create, "sd_tensor_create");
    FIND(tensor_free, "sd_tensor_free");
    FIND(tensor_rank, "sd_tensor_rank");
    FIND(tensor_dim, "sd_tensor_dim");
    FIND(tensor_byte_size, "sd_tensor_byte_size");
    FIND(tensor_data, "sd_tensor_data");
    FIND(ctx_create, "sd_ctx_create");
    FIND(ctx_free, "sd_ctx_free");
    FIND(ctx_set_file_access_callback, "sd_ctx_set_file_access_callback");
    FIND(ctx_set_progress_callback, "sd_ctx_set_progress_callback");
    FIND(generate_image, "sd_generate_image");
    FIND(cancel_generation, "sd_cancel_generation");
    FIND(result_get_image_count, "sd_result_get_image_count");
    FIND(result_get_image, "sd_result_get_image");
    FIND(result_free, "sd_result_free");
    FIND(set_log_callback, "sd_set_log_callback");
#undef FIND
    if (missing) {
        char message[160];
        snprintf(message, sizeof message, "the library has no %s; it is a different version", missing);
        fail(err, errlen, message);
        dlclose(h);
        memset(&sd, 0, sizeof sd);
        return -1;
    }
    sd.handle = h;
    sd.set_log_callback(quiet_log, NULL, false);
    return 0;
}

struct sdb_editor {
    sd_ctx_t* ctx;
    char* paths[3];
    sdb_progress_fn progress;
    void* user;
};

// The only files the library may touch are the model's own, read only: a photo
// being edited can't reach the disk through it.
static bool allow_file(const char* path, sd_dgl_file_access_t access, void* userdata) {
    const sdb_editor* e = userdata;
    if (access != SD_DGL_FILE_READ_MODEL || !path) return false;
    for (int i = 0; i < 3; i++) {
        if (e->paths[i] && strcmp(path, e->paths[i]) == 0) return true;
    }
    return false;
}

static void on_progress(const sd_generation_progress_t* p, void* data) {
    const sdb_editor* e = data;
    if (e->progress && p) e->progress(p->stage ? p->stage : "", p->completed, p->total, e->user);
}

sdb_editor* sdb_editor_create(const char* diffusion_path, const char* llm_path, const char* vae_path,
                              char* err, int errlen) {
    if (!sd.handle) {
        fail(err, errlen, "the editing library is not loaded");
        return NULL;
    }
    if (!diffusion_path || !llm_path || !vae_path) {
        fail(err, errlen, "a model file is missing");
        return NULL;
    }
    sdb_editor* e = calloc(1, sizeof *e);
    sd_opt_t* opt = sd.ctx_opt_create();
    if (!e || !opt) {
        fail(err, errlen, "out of memory");
        goto error;
    }
    e->paths[0] = strdup(diffusion_path);
    e->paths[1] = strdup(llm_path);
    e->paths[2] = strdup(vae_path);
    if (sd.opt_set_string(opt, "diffusion_model_path", diffusion_path) != SD_STATUS_OK ||
        sd.opt_set_string(opt, "llm_path", llm_path) != SD_STATUS_OK ||
        sd.opt_set_string(opt, "vae_path", vae_path) != SD_STATUS_OK ||
        sd.ctx_create(opt, &e->ctx) != SD_STATUS_OK ||
        sd.ctx_set_file_access_callback(e->ctx, allow_file, e) != SD_STATUS_OK ||
        sd.ctx_set_progress_callback(e->ctx, on_progress, e, NULL) != SD_STATUS_OK) {
        fail_sd(err, errlen, "the model could not be opened");
        goto error;
    }
    sd.opt_free(opt);
    return e;
error:
    if (opt) sd.opt_free(opt);
    sdb_editor_free(e);
    return NULL;
}

int sdb_editor_edit(sdb_editor* e, const uint8_t* rgb, int width, int height, const char* prompt,
                    int steps, int64_t seed, sdb_progress_fn progress, void* user,
                    uint8_t** out, int* out_width, int* out_height, char* err, int errlen) {
    if (out) *out = NULL;
    if (!e || !e->ctx || !rgb || !prompt || !out || !out_width || !out_height ||
        width <= 0 || height <= 0 || width % 16 || height % 16) {
        fail(err, errlen, "bad arguments");
        return SDB_FAILED;
    }
    int rc = SDB_FAILED;
    sd_result_t* result = NULL;
    sd_opt_t* opt = sd.img_gen_opt_create();
    const int64_t shape[] = {3, width, height};
    sd_tensor_t* photo = sd.tensor_create(SD_TENSOR_U8, 3, shape, rgb, (size_t)width * (size_t)height * 3);
    if (!opt || !photo) {
        fail_sd(err, errlen, "out of memory");
        goto done;
    }
    const sd_tensor_t* refs[] = {photo};
    if (sd.opt_set_string(opt, "prompt", prompt) != SD_STATUS_OK ||
        sd.opt_set_int(opt, "width", width) != SD_STATUS_OK ||
        sd.opt_set_int(opt, "height", height) != SD_STATUS_OK ||
        sd.opt_set_int(opt, "seed", seed) != SD_STATUS_OK ||
        sd.opt_set_int(opt, "sample.steps", steps) != SD_STATUS_OK ||
        sd.opt_set_string(opt, "sample.method", "euler") != SD_STATUS_OK ||
        sd.opt_set_float(opt, "sample.guidance.txt_cfg", 1.0) != SD_STATUS_OK ||
        sd.opt_set_tensors(opt, "ref_images", refs, 1) != SD_STATUS_OK) {
        fail_sd(err, errlen, "the edit could not be set up");
        goto done;
    }
    e->progress = progress;
    e->user = user;
    sd.cancel_generation(e->ctx, SD_CANCEL_RESET);
    sd_status_t status = sd.generate_image(e->ctx, opt, &result);
    e->progress = NULL;
    e->user = NULL;
    if (status == SD_STATUS_CANCELLED) {
        rc = SDB_CANCELLED;
        goto done;
    }
    if (status != SD_STATUS_OK || !result || sd.result_get_image_count(result) < 1) {
        fail_sd(err, errlen, status == SD_STATUS_OUT_OF_MEMORY ? "not enough memory for this edit" : "the edit failed");
        goto done;
    }
    const sd_tensor_t* image = sd.result_get_image(result, 0);
    if (!image || sd.tensor_rank(image) != 3 || sd.tensor_dim(image, 0) != 3) {
        fail(err, errlen, "the edit returned an unexpected image");
        goto done;
    }
    size_t size = sd.tensor_byte_size(image);
    int w = (int)sd.tensor_dim(image, 1), h = (int)sd.tensor_dim(image, 2);
    if (w <= 0 || h <= 0 || size != (size_t)w * (size_t)h * 3 || !(*out = malloc(size))) {
        fail(err, errlen, "the edit returned an unexpected image");
        goto done;
    }
    memcpy(*out, sd.tensor_data(image), size);
    *out_width = w;
    *out_height = h;
    rc = SDB_OK;
done:
    if (result) sd.result_free(result);
    if (photo) sd.tensor_free(photo);
    if (opt) sd.opt_free(opt);
    return rc;
}

void sdb_editor_cancel(sdb_editor* e) {
    if (e && e->ctx) sd.cancel_generation(e->ctx, SD_CANCEL_ALL);
}

void sdb_editor_free(sdb_editor* e) {
    if (!e) return;
    if (e->ctx) sd.ctx_free(e->ctx);
    for (int i = 0; i < 3; i++) free(e->paths[i]);
    free(e);
}

void sdb_free(uint8_t* buffer, size_t size) {
    if (!buffer) return;
    memset_s(buffer, size, 0, size);
    free(buffer);
}
