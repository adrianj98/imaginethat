# Research: opt-in, downloadable AI models for editing photos on the device

2026-12-08. Research only: no dependencies or app code were added. Sizes and licences were read from model cards, licence files and release pages on this date; anything not confirmed from a primary source is listed under "Not verified". Nothing was timed on the development Mac, which was at load 57 during this work.

## Recommendation

"An LLM that edits photos" is three different things. All three can sit behind one opt-in download screen, and they should be built in this order:

| Step | What the user gets | Model | Download | Runtime | Where |
|---|---|---|---|---|---|
| 1 | **AI tools**: colorize first, then remove object, upscale | DDColor tiny; later MI-GAN, Real-ESRGAN general x4v3 | 135 MB; about 170 MB for all three | ONNX Runtime (MIT), same `.onnx` file on both platforms | Mac first, Android after |
| 2 | **Typed adjustments**: "warmer and moodier" becomes an edit recipe, undoable, no invented pixels | macOS 27: Apple's built-in model. Otherwise Gemma 4 E2B | 0, or about 3.4 GB | Foundation Models, or llama.cpp (MIT), same GGUF on both platforms | Mac first; an experiment until a test shows it is good enough |
| 3 | **Typed content edits**: "make the sky pink" | FLUX.2 klein 4B, 4-bit | about 5 GB | stable-diffusion.cpp (MIT) | Mac only |

- **Build the download manager once, in the Go core**, and ship it with DDColor. DDColor was already agreed, it is the smallest model, and every later model reuses the same manager and the same consent screen.
- **Step 2 is the one that fits ImageThat best**: the model only fills in the recipe that already exists, so the result is undoable, full resolution, and the same on both apps. It is also the least proven: no published result shows a 2B model choosing slider values well without fine-tuning.
- **Step 3 is what most people picture, and the weakest fit**: 5 GB, about a minute per edit on a 16 GB Mac at 512 px, output near 1 megapixel instead of the photo's full resolution, and no realistic Android path today.
- **Every model recommended here is Apache-2.0, MIT or BSD for both code and weights, and not gated**, so nothing changes if ImageThat is later sold or shared widely.

## The three kinds of editing

### 1. Single-purpose tools

Small, predictable, fast. Each takes the photo as an in-memory tensor.

| Tool | Model | Licence (code / weights) | Download | Notes |
|---|---|---|---|---|
| Colorize | DDColor tiny, fp16 ONNX | Apache-2.0 / Apache-2.0 | 135 MB | The model predicts colour at 512 px; the app keeps the photo's own full-resolution lightness, so the result is full resolution. The full DDColor is 912 MB. |
| Remove object | MI-GAN 512 | MIT / MIT (separate weights licence file) | 28 MB | Works on a crop around the mask and blends back, so any resolution. LaMa is the better-known choice at 208 MB (Apache-2.0). |
| Tap to select (optional) | MobileSAM fp16 | Apache-2.0 | 22 MB | A brush needs no model. |
| Remove background | Apple Vision subject mask; ML Kit subject segmentation | OS APIs | 0 | Optional better model: BiRefNet lite, MIT, 115 MB. |
| Upscale | Real-ESRGAN general x4v3 | BSD-3 | 5 MB | Run in tiles. |

Avoid, because the weights are non-commercial: CodeFormer, EdgeSAM, MAT, RMBG-1.4 and 2.0. SAM 3 has a custom licence and is 3.4 GB.

Risk that no upstream addresses: DDColor was trained on ImageNet and MI-GAN on Places2. The licences are permissive, but the datasets have their own terms.

### 2. A vision model that fills in the recipe

The model sees a small copy of the photo plus the typed request and returns the recipe's fields as JSON, held to each field's range by a schema or grammar. The existing renderer does the rest.

**Built into the operating system (no download):**

| | macOS | Android |
|---|---|---|
| API | Foundation Models: image attachment plus `@Generable` typed output | ML Kit GenAI Prompt API (Gemini Nano): image plus typed output |
| Works on | macOS 27 and later with Apple Intelligence. **Not macOS 26**, which the development Mac runs: its model takes text only | A list of flagship phones (Pixel 9 and later, Galaxy S25 and later, others) |
| Limits | 4K to 8K tokens of context | About 4K tokens; typed output is marked experimental; foreground only |

**Downloaded, for everything else:**

| Model | Download (4-bit, with vision part) | Licence | Notes |
|---|---|---|---|
| **Gemma 4 E2B** | 3.4 GB GGUF; 2.6 GB LiteRT-LM file | Apache-2.0, not gated | Google measured 160 tokens/s on an M4 MacBook Pro and 52 on a Galaxy S26 Ultra, about 1.6 GB peak (text only) |
| Qwen3.5-2B | 2.0 GB | Apache-2.0, not gated | Smaller fallback |
| Qwen3-VL-2B | 1.6 GB | Apache-2.0, not gated | Smallest credible |
| Gemma 4 E4B | 5.2 GB | Apache-2.0, not gated | If E2B is not good enough |

Avoid: FastVLM (Apple research licence, no product use), Gemma 3 and 3n (gated, superseded), Liquid LFM models (free only under $10M revenue).

**How well it works is the open question.** The published systems that do this well (MonetGPT, JarvisArt, RetouchIQ) fine-tune 7B models; a general model asked cold did clearly worse (PSNR 17.8 against 23.8 in MonetGPT's comparison). What helps, from PhotoArtAgent and RetouchLLM:

- give the model numbers as well as the picture: histogram, mean brightness, a white-balance estimate;
- render the result and let it look and correct once or twice (three quarters of PhotoArtAgent's images needed more than one pass);
- expect crop to be the least reliable field.

So step 2 starts with a test on public photos, not with app code.

### 3. Generative instruction editing

| Model | Download (4-bit, with text encoder and VAE) | Weights licence | On a 16 GB Mac |
|---|---|---|---|
| **FLUX.2 klein 4B** | about 5 GB | Apache-2.0, not gated | 61 s for 512 px in 4 steps, 5.0 GB peak (one uploader's figure, chip not named, text-to-image) |
| FLUX.3 Image Klein (Oct 2026) | 3.5 GB plus encoder | Gated; free only under $5M revenue; content filter required | No figures found |
| Qwen-Image-Edit 2511 + Lightning | about 17 GB | Apache-2.0 | 5 min 20 s per edit on an M1 16 GB, 11.5 GB peak |
| FLUX.1 Kontext dev | 7 GB plus encoders | Non-commercial, gated | Ruled out |
| DreamLite (ByteDance) | small | Non-commercial weights | Ruled out; otherwise the ideal size |

- **Mac**: stable-diffusion.cpp (MIT) has a C API that takes and returns images as in-memory buffers and runs on Metal. `flux2.c` (MIT) is a smaller alternative.
- **Android**: only per-chip Qualcomm builds are usable (about 18 s at 512 px on a Snapdragon 8 Gen 3). The portable routes take minutes. Not recommended yet.
- **Limits to tell the user about**: the output is about 1 megapixel, so a 24-megapixel photo comes back much smaller unless the edit is confined to a masked region; and the model invents pixels, so the result is a new picture, not an adjustment.

## Runtimes

| Runtime | Licence | For | Mac + Android with one file | Input stays in memory? |
|---|---|---|---|---|
| **ONNX Runtime 1.32** | MIT | Step 1 | Yes. Adds about 39 MB on Mac; Android library 59 MB for all ABIs | Yes. Its Core ML backend writes the *converted model* to a temp folder, which holds no pixels; point it at a folder under `~/.imagethat` |
| Core ML | Apple | Step 1, Mac only | No | Yes; the compiled model is written to disk |
| LiteRT | Apache-2.0 | Step 1 | Mac support is thin (no Swift API) | Yes |
| **llama.cpp + libmtmd** | MIT | Step 2 | Yes, same GGUF | Yes: the image is passed as an RGB buffer. Its vision API is marked experimental |
| mlx-swift-lm | MIT | Step 2, Apple only | No | Not documented |
| LiteRT-LM | Apache-2.0 | Step 2 | Yes; Swift is an early preview | **Writes cache files of undocumented content**: audit before use |
| **stable-diffusion.cpp** | MIT | Step 3 | Android is slow | Yes per its API docs; source not audited |
| Draw Things engine | GPL-3.0 | Step 3 | | Ruled out by licence |

Notes:

- Apple's Background Assets framework and Google Play's asset and AI packs are store-only, and Play's packs cap at 1.5 GB each. Neither suits this.
- Microsoft's Swift package for ONNX Runtime disappeared in November 2026; link the C library directly, the way `libgocryptfs.dylib` is linked today.
- Calling ONNX Runtime from Go needs cgo and a pinned shared library. Keep inference in Swift and Kotlin and put only the download manager in Go.
- These runtimes are not "moving a working system to a different approach": the slider editor and its Go engine stay as they are, and the models are added beside them.

## Keeping decrypted photos off the disk

- Every recommended runtime takes pixels as an in-memory buffer and returns them the same way. Model weights and compiled models on disk contain no photo data.
- Before any runtime ships, add a test like Android's `NoPlaintextOnDiskTest`: run an edit on a marker image, then search the app's folders and the temp folder for it. Unverified today: GPU shader caches and Apple Neural Engine caches.
- No helper process, no file paths for inputs, no profiling or model-dump options switched on.
- A 5 GB model on a 16 GB Mac raises memory pressure, and swap is disk. That is already true of any decrypted photo in memory; large models make it likelier. Refuse to load a model that doesn't fit in free memory.

## Where AI results are stored

A recipe can't hold generated pixels.

- **Step 2 needs nothing new**: its output is a recipe.
- **Steps 1 and 3**: the result becomes **Save Copy** (default) or **Replace**, both of which exist. Slider edits then apply to the copy with an ordinary recipe.
- **Not recommended now**: a stored AI layer (a hidden encrypted image beside the photo, with the recipe applied on top). It keeps the original and the AI result as one item, but it is a new format that both apps, the web server and the copy engine would have to understand.
- **Never** a recipe field that re-runs a model whenever the photo is shown: slow, and the picture would change when the model does.

## The opt-in download, end to end

```mermaid
flowchart LR
  A[Tap an AI tool] --> B[Consent sheet]
  B -->|Download| C[Free-space check]
  C --> D[Download to .part, resumable]
  D --> E[SHA-256 matches manifest?]
  E -->|yes| F[Rename, mark ready]
  E -->|no| G[Delete, report]
  B -->|Not now| H[Nothing fetched]
```

1. **Nothing is fetched until the user agrees.** The list of models is a manifest compiled into the app, so even showing the list makes no network request.
2. **Manifest entry**: id, version, what it does, licence name and link, minimum app version, and for each file a URL pinned to a commit, its size and its SHA-256.
3. **Consent sheet**, shown when the user first picks an AI tool or opens Settings > AI models:
   - what the tool does, and that it runs on this device and photos never leave it;
   - download size and disk space needed;
   - licence name with a link;
   - "Downloads from huggingface.co, which will see your IP address";
   - on Android, Wi-Fi only by default.
4. **Hosting**: Hugging Face, the model's own repository, at a pinned commit. Its documentation names downloads by apps as an expected use; the anonymous limit is 3,000 requests per 5 minutes per IP. Range requests work. Send a generic User-Agent and nothing that identifies the user.
   - No mirror at first. If one is needed later, Cloudflare R2 costs about $0.15 a month for 20 GB with free egress, and only Apache or MIT models may be re-hosted, with their licence and notice files beside them.
   - GitHub Releases caps each file at 2 GiB.
5. **Download**: check free space for the size plus a margin; write to `<name>.part`; resume with a `Range` request made to the pinned URL (Hugging Face redirects to a signed address that expires, so don't resume against that); hash while writing; on a match fsync and rename; write a "ready" marker only when every file of the model has passed.
6. **Trust only the SHA-256 in the manifest.** Accept data formats only (ONNX, GGUF, safetensors); never download code or pickle files.
7. **Storage**: Mac `~/.imagethat/models/<id>/<version>/`, excluded from Time Machine. Android `noBackupFilesDir/models/…`, with `StorageManager.getAllocatableBytes` for the space check.
8. **Settings list**: each model's size on disk, pause, resume, cancel, **Remove**, and the total.
9. **Updates** come with a new app version's manifest, are offered and never automatic, download beside the old version, and replace it only after verifying.
10. **Failures**: on a rate limit, wait as the response says; if the file is gone upstream, say so and keep the installed copy working.

**Where the code lives.** The manifest, resumable download, hashing and atomic rename go in the Go core as `core/models`, used by both apps, next to the copy engine that already does verified, resumable transfers. Android wraps it in a user-initiated data transfer job (API 34 and later) or a foreground worker, because the system otherwise stops long downloads.

Cautionary examples: Chrome downloads its 4 GB model on first use with no remove button, and Apple Intelligence reached 14 to 30 GB with no removal path; both drew complaints. Size up front and a Remove button are the two things users ask for.

## First step to build

**The download manager plus colorize on the Mac.** About 1.5 to 2 weeks.

| Part | Rough size |
|---|---|
| `core/models` in Go: manifest, resumable download, SHA-256, rename, remove, tests against a local HTTP server with faults | 3 days |
| Mac: Settings > AI models list and the consent sheet | 2 days |
| ONNX Runtime linked into the Mac app; DDColor tiny pre- and post-processing; Colorize button that ends in Save Copy or Replace | 3 days |
| No-plaintext-on-disk test; checks on real black-and-white photos, including whether fp16 gives clean colour through the Core ML backend | 1 to 2 days |

Then, each about a week: Android colorize on the same manager and the same file; object removal and upscale; the step 2 test.

Before step 2 or 3 goes further, one thing needs the user's go-ahead: downloading 3 to 5 GB of models onto the development Mac to measure quality and speed.

## Not verified

- Any timing on an M3 with 16 GB. The figures above are vendors' or uploaders'.
- That stable-diffusion.cpp and llama.cpp write no temp files during inference: their API docs and a search of the vision sources say so; the code was not audited.
- GPU shader caches and Neural Engine caches for every runtime.
- Whether a non-App-Store app needs an entitlement for Foundation Models; an Apple forum answer says it works.
- Whether ML Kit's typed output can be combined with an image.
- DDColor fp16 quality through ONNX Runtime's Core ML backend; one Core ML port warns of fp16 overflow.
- Hugging Face's byte allowance for anonymous downloads, which is not published.
- The macOS version that introduced the Vision subject mask (believed to be 14, the app's minimum).

## Sources

Models
- DDColor: https://github.com/piddnad/DDColor · https://huggingface.co/piddnad/DDColor-models
- MI-GAN: https://github.com/Picsart-AI-Research/MI-GAN · LaMa: https://github.com/advimman/lama
- MobileSAM: https://github.com/ChaoningZhang/MobileSAM · BiRefNet: https://github.com/ZhengPeng7/BiRefNet
- Real-ESRGAN: https://github.com/xinntao/Real-ESRGAN
- Gemma 4 E2B: https://huggingface.co/google/gemma-4-E2B-it · https://huggingface.co/ggml-org/gemma-4-E2B-it-GGUF · https://developers.google.com/edge/litert-lm/models/gemma-4
- Qwen: https://huggingface.co/unsloth/Qwen3.5-2B-GGUF · https://huggingface.co/Qwen/Qwen3-VL-2B-Instruct-GGUF
- FastVLM licence: https://github.com/apple/ml-fastvlm/blob/main/LICENSE_MODEL
- FLUX.2 klein 4B: https://huggingface.co/black-forest-labs/FLUX.2-klein-4B · https://huggingface.co/leejet/FLUX.2-klein-4B-GGUF
- FLUX.3 Image Klein: https://huggingface.co/black-forest-labs/flux-3-image-klein
- Qwen-Image-Edit: https://huggingface.co/Qwen/Qwen-Image-Edit-2511 · DreamLite: https://github.com/ByteVisionLab/DreamLite
- Slider prediction: MonetGPT https://arxiv.org/html/2505.06176 · JarvisArt https://arxiv.org/html/2506.17612 · PhotoArtAgent https://arxiv.org/html/2505.23130

Runtimes and OS APIs
- ONNX Runtime: https://github.com/microsoft/onnxruntime/releases/tag/v1.32.0 · https://onnxruntime.ai/docs/execution-providers/CoreML-ExecutionProvider.html
- llama.cpp vision: https://github.com/ggml-org/llama.cpp/blob/master/tools/mtmd/mtmd.h · https://github.com/ggml-org/llama.cpp/blob/master/docs/multimodal.md
- stable-diffusion.cpp: https://github.com/leejet/stable-diffusion.cpp · flux2.c: https://github.com/antirez/flux2.c
- mlx-swift-lm: https://github.com/ml-explore/mlx-swift-lm · LiteRT-LM: https://github.com/google-ai-edge/LiteRT-LM
- Foundation Models images: https://developer.apple.com/documentation/foundationmodels/analyzing-images-with-multimodal-prompting
- ML Kit Prompt API: https://developers.google.com/ml-kit/genai/prompt/android/get-started

Download
- Hugging Face limits and terms: https://huggingface.co/docs/hub/rate-limits · https://huggingface.co/terms-of-service
- GitHub Releases limits: https://docs.github.com/en/repositories/releasing-projects-on-github/about-releases
- Cloudflare R2 pricing: https://developers.cloudflare.com/r2/pricing/
- Background Assets is store-only: https://developer.apple.com/support/terms/apple-developer-program-license-agreement/
- Android user-initiated transfers: https://developer.android.com/develop/background-work/background-tasks/uidt
- Play on-device AI packs: https://developer.android.com/google/play/on-device-ai
- Reference implementations: https://github.com/ollama/ollama/blob/main/server/download.go · https://github.com/google-ai-edge/gallery
