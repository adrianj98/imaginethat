// A small C interface over stable-diffusion.cpp (MIT, see
// LICENSE-stable-diffusion.cpp.txt) for editing a photo from a typed
// instruction.
//
// The library is loaded at run time with sdb_load, so the app builds and runs
// without it. Pixels go in and come out as memory buffers. While an editor
// exists the library may read only its three model files and may write no
// file at all.
#ifndef SDBRIDGE_H
#define SDBRIDGE_H

#include <stddef.h>
#include <stdint.h>

// Loads libstable-diffusion.dylib from path. Returns 0, or -1 with a message
// in err. Safe to call again once loaded.
int sdb_load(const char* path, char* err, int errlen);
// 1 once sdb_load has succeeded.
int sdb_loaded(void);

typedef struct sdb_editor sdb_editor;

// Called on the editing thread. stage is "loading", "sampling" and so on;
// total is 0 when unknown.
typedef void (*sdb_progress_fn)(const char* stage, int64_t completed, int64_t total, void* user);

// An editor for one model: its diffusion, text-encoder and VAE files. The
// weights are read on the first edit and stay loaded until sdb_editor_free.
// Returns NULL with a message in err.
sdb_editor* sdb_editor_create(const char* diffusion_path, const char* llm_path, const char* vae_path,
                              char* err, int errlen);

#define SDB_OK 0
#define SDB_CANCELLED 1
#define SDB_FAILED -1

// Edits a photo. rgb is width * height * 3 bytes, rows top to bottom, with no
// padding; width and height must be multiples of 16. On SDB_OK *out holds
// *out_width * *out_height * 3 bytes in the same layout; release it with
// sdb_free. One edit at a time per editor.
int sdb_editor_edit(sdb_editor* editor, const uint8_t* rgb, int width, int height, const char* prompt,
                    int steps, int64_t seed, sdb_progress_fn progress, void* user,
                    uint8_t** out, int* out_width, int* out_height, char* err, int errlen);

// Stops the edit in progress; sdb_editor_edit then returns SDB_CANCELLED.
// Safe from any thread.
void sdb_editor_cancel(sdb_editor* editor);
void sdb_editor_free(sdb_editor* editor);

// Wipes and frees a buffer returned by sdb_editor_edit.
void sdb_free(uint8_t* buffer, size_t size);

#endif
