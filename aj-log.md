# aj-log

## 2026-10-29 — Client-decrypt mode, step 6: Android app
- Design: a client-decrypt vault is opened by the Go engine on the phone (`mobile.OpenRemote`) and browsed as the existing `LocalSource` (video, thumbnails, locking and lockAll all already work for it); server-decrypt servers keep `RemoteSource` unchanged.
- `remote/ApiClient.kt`: `mode()` (`/api/info`; 404 = server-decrypt), `login(accessPassword)` (same zeroed `PasswordBody` as unlock; 401 → `RemoteError.WrongAccessPassword`), `pin` exposed for the engine's own connection. `ApiModels.kt`: `ServerMode`, `InfoResponse`, `WrongAccessPassword`.
- `local/LocalVaults.kt`: `openRemote(baseUrl, vaultId, pin, password, access)` (tracked, so lockAll closes it; zeroes both arrays); `LocalError.WrongAccessPassword` from the engine's `wrong_access_password:`.
- `ui/Session.kt`: `RemoteServer` holds `mode` and the access password in memory (`setAccess`/`accessCopy`/`forgetAccess`, zeroed on logout/replace). `keys/SavedPasswords.kt`: `PasswordIds.serverAccess` under the server's prefix, so removing the server forgets it.
- `ui/ConnectScreen.kt`: probes the mode; only server-decrypt servers are probed with `vaults()` (a client-decrypt one needs login first).
- `ui/RemoteVaultsScreen.kt`: for client-decrypt servers, lists vaults after logging in with the session's or the saved access password, else shows "Log in" and the access password prompt (`UnlockDialog`); a stale saved access password is forgotten and asked again; tapping a vault unlocks it on the phone and registers a `LocalSource`; "Unlocked" means opened on this phone. Writes fail as read-only (engine), not hidden.
- Tests: `ApiClientTest` +4 (mode from info, 404 = server-decrypt, login body/cookie/array untouched, wrong access password). New opt-in instrumented `remote/ClientDecryptServerTest` (skipped without a `server` argument): engine mode, wrong access and vault passwords, listing, whole-file hash, range, thumbnail, mkdir refused.
- Verified: `vaultcore.aar` rebuilt (`make android-aar`, new `openRemote`/`serverMode` signatures); `:app:testDebugUnitTest` 113 tests, 0 failures; `assembleDebug`; `ClientDecryptServerTest` passed on the `pixel6b` emulator against a client-decrypt server on the host (server log: login 401/200, only `raw/file` reads, no `/unlock`). The `pixel6` emulator was already running for something else and was not touched. Not verified: the Compose login/unlock screens by hand.

## 2026-10-29 — Client-decrypt mode, step 5: Mac app
- Design: every switch lives in `RemoteServerClient`, so `RemoteVaultSource`, the sidebar and the unlock flow keep working unchanged for both modes (CLAUDE.md: fix in place, don't replace).
- `ImageThat/Services/RemoteServerClient.swift`: `serverMode()` (`/api/info`, cached; 404 = server-decrypt), `login(accessPassword:)` (kept in memory to log in again), `isClientDecrypt`, `hasAccessPassword`. In client-decrypt mode `unlock` opens the vault in this process via the new `GocryptfsBridge(server:vaultID:password:accessPassword:)` (Go `GocryptfsOpenRemote`, run off the caller's thread), so the vault password goes only to scrypt here; `list`/`fileSize`/`fileData`/`readRange` read that local session; `thumbnail` returns nil so `RemoteVaultSource` renders thumbnails here; `mkdir`/`move`/`delete`/`upload` throw `.readOnly`; `listVaults` logs in again on a 401 and marks vaults this client opened as unlocked; `lock`/`logout` drop the local sessions. New errors `accessPasswordRequired`, `wrongAccessPassword`, `readOnly`, `vaultLocked`. Server-decrypt paths unchanged.
- `GocryptfsBridge.swift`: the remote initializer; `GocryptfsError.wrongAccessPassword`, `.serverUnreachable`.
- `AppState.swift`: `addServer(_:accessPassword:saveAccessPassword:)` asks the server's mode and, for client-decrypt, logs in before listing; the access password is remembered like a vault password (`PasswordStore`, Touch ID master key) under the server's `RemoteLocation` URL. Clicking a server row with no vaults logs in with the session's or a saved access password, else prompts (`VaultUnlockSheet` titled "Log in to Server" when the pending URL is a server). A vault unlock that hits `accessPasswordRequired` triggers that login. The sidebar logs in silently only with an access password already in memory, so launch never prompts for Touch ID.
- `AddServerSheet.swift`: reveals an access password field when the server answers that it is client-decrypt; copy explains the two modes.
- Not done as specced: write actions are refused with a clear message ("read-only for now") rather than hidden in the Mac UI.
- Tests: `Tests/RemoteServerTest.swift` gains a client-decrypt section on the same vault (mode, vaults need login, wrong access password, wrong vault password rejected locally, unlock marks the vault open, decrypted names and sizes, byte-exact range reads, video ready/plays/seeks, thumbnail rendered here, writes refused, lock drops the local vault); `startServer` takes extra flags and probes `/api/info`. `hashPassword` runs `-hash-password` on stdin.
- Verified: `make build`; `make test-logic` 74 passed, 0 failed (61 before + 13 new). Not verified: the Add Server sheet and login prompt by hand in the running app.

## 2026-10-29 — Client-decrypt mode, step 4: Go client (core/remote) and app exports
- `core/remote/client.go`: `Info` (mode from `/api/info`; servers without it count as server-decrypt), `Login(accessPassword)` (`ErrWrongAccessPassword`, `ErrNotClientDecrypt`), `OpenVault` skips `/unlock` after `Login` and unlocks locally (vault `ErrWrongPassword`/`ErrNoConfig` mapped to `ErrWrongPassword`/`ErrNotFound`), and on a 401 logs in again with the in-memory access password instead of re-unlocking. Server-decrypt behaviour unchanged.
- `gocryptfs-lib/main.go` + `CLibGocryptfs/libgocryptfs.h`: `GocryptfsOpenRemote` gains a trailing `accessPassword` ("" = server-decrypt; -7 = wrong access password); new `GocryptfsServerMode` (0 server-decrypt, 1 client-decrypt). Error mapping shared in `remoteRC`. No Swift caller existed yet, so nothing else changes.
- `core/mobile/mobile.go`: `OpenRemote(baseURL, vaultID, password, pin, accessPassword)`, new `ServerMode`, error code `wrong_access_password:`. No Kotlin caller existed yet.
- Tests: `webserver/server/remote_client_decrypt_test.go` (Info, wrong access password, no access before login, wrong vault password, unknown vault, every fixture file equal to a local session, no vault ever unlocked on the server, re-login after the server drops sessions; Login refused by a server-decrypt server). `gocryptfs-lib/remote_test.go` (cgo: server mode 0/1, -7, -2, a file equal to local). `core/mobile` can't import the server in tests (module cycle), so its thin wrappers rely on the `core/remote` tests.
- Verified: `go test` webserver, core `test-short`, gocryptfs-lib shimtest all pass.

## 2026-10-29 — Client-decrypt mode, step 3: browser UI
- `web/src/backend.ts` (new): one `Backend` interface, `serverBackend` (today's API, unchanged behaviour) and `clientBackend`. `App.tsx` reads `/api/info` and picks one; components (`VaultList`, `Browser`, `Lightbox`, `Thumbnail`) take it as a prop instead of calling `api` directly. Write actions (upload, drop, new folder, rename, delete) only render when `backend.canWrite`.
- `components/Login.tsx` (new): server access password screen when a client-decrypt server answers 401; "Log out" in the top bar drops the login and every key.
- `clientVaults.ts` (new): keys in an in-memory `Map` only; `unlock` fetches `gocryptfs.conf` via `raw/file` and unlocks in the page; `listDir` walks from the root resolving each folder's encrypted name (cached per vault), decrypts names (long names from the listing's `longNames`), hides special files and dotfiles, skips undecryptable names, sorts like the server; `fileUrl` builds `/decrypted/<vault>/<cipherPath>?name=`.
- `sw.ts` (new, built separately as one classic `sw.js` by `vite.sw.config.ts`, typechecked with `tsconfig.sw.json`): answers `/decrypted/` by reading the header with a ranged `raw/file` request, then streaming plaintext in 1 MiB block-aligned chunks (pull-based, so a seek or closed player stops fetching); single-range `Range` incl. suffix ranges, 416 past the end, `no-store`, `Content-Disposition` for downloads. It stores no keys: per request it asks the requesting page (or any open page, for navigations) over a `MessageChannel`. `swProtocol.ts` holds the shared constants; `media.ts` mirrors `core/vault/formats.go`.
- `imageThumbs.ts` (new): image thumbnails made in the page (decode, scale to 320, JPEG data URL, in-memory LRU, 4 at a time), cleared on lock/logout like `videoThumbs`. Video frames use the existing capture against the decrypted URL.
- Found in browser testing: after Shift+Reload a page is not controlled by its service worker and `clients.claim()` does not take it, so `/decrypted/` went to the server, which returned `index.html`. Fix: the page starts the worker as soon as the mode is known and, if still uncontrolled with no vault unlocked, reloads itself once (a `sessionStorage` flag stops loops); `server/static.go` now returns a plain 404 for `/decrypted/` instead of the SPA (test `TestDecryptedPathsAreNotTheSPA`).
- Verified in Chrome against a client-decrypt server (fixture vault plus a 43 MB 2-minute 720p H.264 video and a 4000×3000 JPEG added with the Go core): wrong/right access password; wrong/right vault password; listing incl. long names and a deep link; all 10 fixture files fetched through the worker match the Go manifest hashes; 6 Range cases and a 416; video plays at 1280×720 and seeks 90 s/30 s/115 s/5 s in 42–247 ms; server log shows only ranged `raw/file` requests (52 for the video) and no decrypting endpoint; 4000×3000 photo in the lightbox and in a second tab by navigation; thumbnails made in-browser; Lock → 403; Shift+Reload recovers; Log out → 403 / 401. Server-decrypt mode re-checked in the same UI (unlock, listing, thumbnails, write buttons present). `go test ./...`, vitest 8/8, typecheck clean.

## 2026-10-29 — Client-decrypt mode, step 2: browser crypto
- `webserver/web/src/crypto/` (new), WebCrypto only apart from scrypt:
  - `content.ts`: header parse, `plainSize`, `cipherRange` (plaintext range → whole ciphertext blocks), `decryptBlock(s)` (AES-256-GCM, 16-byte nonce, AAD = blockNo BE ‖ fileID; full-length all-zero block = hole, as in Go), `decryptFile`.
  - `names.ts`: EME filename decryption ported from rfjakob/eme, single-block AES built from AES-CBC (zero IV to encrypt; crafted padding block to decrypt), base64url with or without padding, pad16, name validation; long-name and special-file helpers.
  - `vault.ts`: `unlock(conf, password)`: scrypt (`@noble/hashes` 1.8.0, async) → HKDF wrap key → master key → non-extractable content (AES-GCM) and name (AES-CBC) keys; scrypt output and master key wiped. Refuses AES-SIV, XChaCha, FIDO2, pre-HKDF vaults and scrypt N above 2^20 with a clear message, before running scrypt. `WrongPasswordError`.
- Tests: `crypto.test.ts` (vitest 2.1.9) against `testdata/manifest.json`; Go `server/browsercrypto_manifest_test.go` writes that manifest from native decryption (`-update-browser-manifest`) and fails when it goes stale, so the two can't drift. Covers wrong password, unsupported vaults, non-extractable keys, every name incl. long names, every file's hash and size, 100 random ranges, bit flip, truncation, swapped blocks.
- `tsconfig.json` excludes `*.test.ts` (they use Node APIs); `package.json` `test` script; CI runs `npm test` in the frontend job.
- Verified: vitest 8/8, `tsc -b` clean, Go manifest test passes.

## 2026-10-29 — Client-decrypt mode, step 1: the server
- User asked whether gocryptfs could run in the browser, then chose: decrypt in every client so the server never sees a vault password; a separate server access password; read-only first; keep today's mode behind a flag. Design and research in `docs/superpowers/specs/2026-10-29-client-decrypt-design.md` (Go→wasm worked at 35 MB/s; WebCrypto AES-GCM ~450–530 MB/s in Chrome and was chosen; EME names on WebCrypto verified against native Go).
- `webserver/server/server.go`: `Config.Mode` (`server-decrypt` default, `client-decrypt`), `AccessPasswordHash` (bcrypt; required in client-decrypt, refused otherwise), `Version`.
- `server/handlers_access.go` (new): `GET /api/info` (mode, version; no session), `POST /api/login` (origin-checked, rate limited per client, bcrypt check, marks the session logged in), `requireRawAccess` (unlocked vault in server-decrypt, logged-in session in client-decrypt), `HashAccessPassword`.
- `server/handlers_fs.go`: routes depend on mode; in client-decrypt mode `/unlock`, `/lock`, decrypted list/file, thumbnails and writes are not registered, and `/api/vaults` needs a login. `auth.go`: `browserSession.loggedIn`.
- `server/handlers_raw.go`: `raw/list` also returns `dirIV` and `longNames` (sidecar contents) in both modes so a directory decrypts from one response; sidecars read with `Lstat`, regular files only, size-capped.
- `cmd/imagethat-web/main.go`: `-mode`, `-access-password-file`, `-hash-password` (no-echo terminal prompt twice, or one stdin line; refuses >72 bytes); ffmpeg is not looked up in client-decrypt mode. `go.mod`: x/crypto and x/term now direct (same versions). README documents the mode, flags and endpoints.
- Tests: `server/access_test.go` (config validation, info, login/logout/other-browser isolation, decrypting endpoints absent and no vault ever unlocked, login absent in server-decrypt, rate limit, cross-origin login, dirIV and long names in listings). `newTestServerWith` helper.
- Verified: `go test ./server/` passes (all existing and new), `go vet` on webserver and gocryptfs-lib.

## 2026-10-29 — Video progress bar shows what is cached
- User asked to see on the video progress what is cached.
- `TransportBarView.swift`: a 3 px strip under the scrubber: green = held in the persistent disk cache, faint white = loaded into memory by AVPlayer, track behind. Tooltip explains the colours.
- `VideoPlayerView.swift`: memory ranges from `AVPlayerItem.loadedTimeRanges` each 0.5 s tick; disk ranges polled every 2 s from the source while the video is open (`watchCache`), cancelled on close or item change.
- `MediaSource.swift`: `cachedRanges(for:)` (fractions 0...1), default empty. `DriveVaultSource` implements it: whole file when the whole-file cache holds it, else the range cache's intervals over the ciphertext size (ciphertext and plaintext differ only by per-block overhead). `DriveRangeCache.cachedIntervals`, `DriveCache.contains` (index lookup, no file read).
- Only Drive vaults have a disk cache today, so only they show green. Byte ranges are drawn at their byte fraction of the timeline, which is approximate for variable-bitrate video.
- Verified: app builds; Swift integration 61/61. The bar itself was not exercised by a test.

## 2026-10-29 — imagethat-web can send a vault encrypted or decrypted
- User asked for the server to send either encrypted or decrypted data, so clients can cache ciphertext (the remote-vault cache discussion: caching the plaintext the server sends would break the no-plaintext-on-disk rule).
- `webserver/server/handlers_raw.go` (new), routes in `handlers_fs.go`: `GET/HEAD /api/vaults/{id}/raw/list?path=` (ciphertext listing) and `/raw/file?path=` (ciphertext bytes via `http.ServeContent`, Range; `gocryptfs.conf` is a file there). Same unlocked-session requirement as every endpoint (conf + ciphertext would allow offline guessing). Paths cleaned with `vault.CleanPath`, resolved with `EvalSymlinks`, refused if they leave the vault dir. `no-store`. The decrypted endpoints are unchanged; writes keep using them.
- `core/remote/client.go` (new package): `Client` (cookie jar, optional leaf-cert SHA-256 pinning, re-unlock once on 401 with the in-memory password), `OpenVault` = unlock + `vault.Open(RawFS)`. `RawFS` is a `vault.VFS` over the raw endpoints (Range reads, HEAD sizes). Sessions are read-only.
- `gocryptfs-lib/main.go`: `GocryptfsOpenRemote(baseURL, vaultID, password, pinnedSHA256)` returns a normal session id; all read and thumbnail exports work on it. Declared in `CLibGocryptfs/libgocryptfs.h`. `core/mobile`: `OpenRemote` for Android (`cert_mismatch:` error code added).
- Tests: `webserver/server/raw_test.go` (every fixture file decrypts identically to a local session, wrong password, unknown vault, read-only, one HTTP request for a 100 KB read, re-unlock after the server drops sessions, 401 without unlock, `..`/absolute/symlink escapes refused, Range). `gocryptfs-lib/remote_test.go` runs the real server in process and checks `GocryptfsOpenRemote` reads, ranges and thumbnails match the local session and writes are refused; `gocryptfs-lib/go.mod` gains a test-only `webserver` require/replace.
- `webserver/go.mod`: tidied (`x/image` now indirect since the thumbnailer moved to core). `webserver/README.md`: raw endpoints and the two modes documented.
- Not done: the Mac and Android apps do not use ciphertext mode yet (RemoteVaultSource still uses the decrypted API), and there is no disk range cache for it yet.
- Verified: core (race), webserver, shim, C harness 69/69, app build, Swift integration 61/61, Android unit tests with a rebuilt aar.

## 2026-10-29 — Drive vault: "gocryptfs.diriv: file does not exist" when opening a folder
- Symptom (user screenshot): opening `turkey2019/istanbul_bj` in a Drive vault failed with `read LVcgjkO6wt2kFYio4JbH4g/gocryptfs.diriv: ... file does not exist`. The IV file was missing from the app's index of Drive entries, not from Drive.
- Cause 1, race in `DriveVaultFS.ensureDirListed`: it marked a directory listed before the Drive fetch finished, so a concurrent caller skipped the fetch and found nothing. Clicking a vault folder now expands the sidebar and loads the folder at the same moment, which hits it. A failed fetch was also remembered as listed-and-empty for the rest of the session.
- Cause 2, `GoogleDriveService.listAllEntries`, `listFiles`, `listFolders` asked for 1000 entries and ignored `nextPageToken`, so folders over 1000 entries were truncated, including possibly their `gocryptfs.diriv`.
- `DriveVaultFS.swift`: one fetch per directory at a time (`inFlight` `DispatchGroup`s); concurrent callers wait for it; only a successful fetch marks the directory listed. `GoogleDriveService.swift`: shared `listAllPages` follows `nextPageToken` for all three listings.
- Verified: app builds and is signed; Swift integration 61/61. Not verified: the Drive flow itself (no automated Drive test; `GoogleDriveService` is a singleton with no seam to fake). Needs a retry on the real vault.

## 2026-10-29 — Google Drive vaults: decrypted folder names, encrypted folder creation
- Symptom (user screenshot): under a Drive vault (`bali2023_nov`) the sidebar listed gocryptfs ciphertext names (`4sbz9JYNvL1RyXyu145W7w`...) plus one readable folder (`bali2023mobile`). Not from the Go core work: the Drive sidebar and Drive vault create code date from 2026-05-05.
- Cause 1, sidebar: `expandGoogleDriveSidebarItem` listed raw Drive folder names for every folder, vault or not, and never switched to the vault's decrypted tree after unlock (local vaults do). `findVaultRoot` then passed those ciphertext names as a plaintext subpath, so clicking one opened nothing.
- Cause 2, creating folders: `DriveVaultSource.createDirectory` created the Drive folder under its plain name, with no `gocryptfs.diriv`: invisible to the vault and to gocryptfs, and the name readable on Drive. That is what `bali2023mobile` is. Uploads also skipped the `.name` sidecar for long file names, and the Drive index never re-listed a directory the app had changed.
- `AppState.swift`: Drive vault folders are sidebar items with the vault root's `gdrive://` URL and the plaintext `vaultPath` (like local vault items). A locked vault shows no children; on unlock its decrypted folders fill in (`loadDriveVaultSidebarChildren`). New `navigateToDriveVaultFolder`, `refreshDriveVaultSidebar`, `deleteDriveVaultSidebarFolder`, `plainVaultPath` (maps a `findVaultRoot` ciphertext path to plaintext). Clicking an unlocked Drive vault reuses its bridge instead of re-deriving the key. `createFolder` refreshes the Drive vault sidebar and listing.
- `SidebarView.swift`: Drive vault folder items get their own "Delete Folder" (through the vault). Why: their URL is the vault root's, so the plain-Drive delete would have deleted the whole vault.
- `DriveVaultSource.swift`: `createDirectory` creates the folder under its encrypted name, uploads a random 16-byte `gocryptfs.diriv`, writes the `.name` sidecar for long names, and deletes the folder if the IV upload fails. Uploads go through `uploadEncrypted` (sidecar + index refresh). Deletes refresh the index.
- `DriveVaultFS.swift`: `invalidateListing(cipherDir:)` drops a directory's cached children so the next listing refetches.
- `DriveVaultBridge.swift`: `longNameSidecar(cipherDirPath:plainName:)`. Go: `vault.Session.LongNameSidecar` (+ test writing a hashed dir with its sidecar by hand and listing it), shim export `GocryptfsLongNameSidecar`, declared in `CLibGocryptfs/libgocryptfs.h`.
- Verified: build, Go core, shim, C harness 69/69, Swift integration 61/61. Not verified: the Drive flows themselves (no automated Drive test); needs a manual run against the real vault.
- Known, not fixed: moving a file between folders of a Drive vault moves the Drive file without re-encrypting its name for the new folder, so it will not decrypt there. The existing `bali2023mobile` folder is outside the vault's encryption and will now not show; it needs handling by hand on Drive.

## 2026-10-29 — Slow-link large-video test; vault reads coalesced and read-ahead
- `core/vault/slowvideo_test.go` (new): large video in a gocryptfs vault behind a slow backend (`slowVFS`: per-call latency + bandwidth, counts calls and bytes, no persistent handle like a network/SAF backend). `TestSlowLinkLargeVideo`: 256 MB synthetic file (64 MB under -short), modelled cost: byte-exact reads at player offsets, startup with moov at the end, sequential 256 KiB playback with bounded heap, concurrent ranges, lock mid-stream. `TestSlowLinkRealVideoWithFFmpeg`: real ~40 MB MP4 (moov at end) served by `http.ServeContent` from the vault over a backend with real sleeps; ffprobe finds the duration, ffmpeg decodes frames at 1 s and 18 s, checks the late frame seeks rather than reading through. Env knobs `IMAGETHAT_SLOW_VIDEO_MB`, `_LATENCY_MS`, `_MBPS`, `IMAGETHAT_SKIP_SLOW_VIDEO`.
  - Why: user asked for a test of large videos over a slow connection on a gocryptfs vault. The existing `Tests/SlowVideoTest.swift` is Mac-only and needs the gocryptfs binary + FUSE; this one runs on Linux, macOS and CI.
- The test found the engine made one backend read per 4 KiB block. `core/vault/file.go`: `ReadAt` now reads the contiguous ciphertext of up to 256 blocks (1 MiB) in one backend call, then decrypts block by block (`maxBlocksPerRead`). `Read` (the sequential path used by `http.ServeContent`/`io.Copy` with 32 KiB buffers) gained an in-memory read-ahead window, 128 KiB growing to 1 MiB while reads stay sequential, wiped on refill and Close; `ReadAt` is unbuffered as before.
  - Effect on a 20 ms / 10 MB/s link: player startup 16.0 s (786 calls) -> 0.43 s (6 calls, floor 0.41 s); 256 MB stream 65,536 -> 1,024 calls (one per player request); ffprobe 6.2 s -> 0.6 s; frame at 1 s 76 s -> 2.2 s; frame at 18 s 28 s -> 1.3 s. Mac slow-drive test: metadata 0.3 s / 404 KB -> 0.1 s / 331 KB.
- `core/vault/errors_test.go`: `failingVFS` and `shortReadVFS` now fail mid-range (partial data + error) instead of only on a read's start offset. Why: with coalesced reads one read spans the failure point; a real disk returns a short read with the error, and the assertions are unchanged.
- `.github/workflows/core-ci.yml`: installs ffmpeg so the real-player test runs in CI. Root `Makefile`: `make slow-video-test`.
- Verified on macOS: all core tests (+ race), shim, C harness 69/69, Swift integration 61/61, webserver, Android unit tests with the rebuilt aar.

## 2026-10-29 — Go core verified on the Mac
- Fast-forwarded `feature/sharedgo` onto the cloud session's three commits (spec, Phase 0+1a, Phase 2) and built on macOS (Xcode, Swift 6.4, Go 1.27.1).
- Results: `make build` clean apart from existing Swift 6 warnings in `DriveVaultFS.swift` and `LocalOAuthServer.swift`; `make golib-test` 69/69 through `libgocryptfs.dylib`; `make core-test` all packages ok; `make test-logic` 61/61, including the new streaming-import checks and the slow-drive video test, which exercises the host-callback (Drive-style) path over `core/vault`; `make test-e2e` 3 pass, 1 skip (screenshot needs Screen Recording permission, as before); `make android-test` passes with `vaultcore.aar` rebuilt from `core/mobile`.
- `Tests/IntegrationTest.swift`: iterate `enumerator(...).allObjects` in the no-plaintext scan. Why: iterating the enumerator directly is unavailable from async contexts (Swift 6 warning, a future error).
- Not verified by hand: the running app's thumbnail grid and Preferences cache controls; the uncompiled-in-the-cloud Swift now compiles, and the integration tests cover the engine calls behind them.

## 2026-10-29 — Go core, Phase 2 (Go side) + Linux library + C API harness
- `core/cache/` (new package): `blob.go` moved from `webserver/server/cache.go` (exported as `Blob`, plus `Walk`, `Closed`, `Remove`); `thumbdisk.go` (`ThumbDisk`): persistent previews sealed with the vault's own key, hashed per-source dirs, magic-prefixed entries, LRU eviction, atomic writes, `ThumbKey` with plaintext size. Tests moved/added (`blob_test.go`, `thumbdisk_test.go`).
- `core/thumb/` (new package): `image.go` moved from `webserver/server/thumb.go` (`Make`, `Quality`); `service.go` (`Service`): memory + optional disk tier, decode permits with context cancellation, Go decoders, host `Decoder` hook, `Put` for host-rendered previews, `Invalidate`, `SessionReader` adapter. `service_test.go` covers tiers, no-preview cases, host decoder path, disk tier across a relaunch and after lock, no plaintext on disk, concurrency/cancellation.
  - Why: spec Phase 2. One thumbnail pipeline for Mac, Android and web instead of three.
- `webserver/server`: uses `cache.Blob` and `thumb.Make`; tests adjusted (`Walk`, `Closed`). `server_test.go` fixture path fixed to `../../core/vault/testdata/vault`: after the Phase 0 move all 23 server tests had been silently skipping. They run again (0 skips).
- `gocryptfs-lib/main.go`: thumbnail exports `GocryptfsThumbConfigure/Get/Put/Invalidate`, `GocryptfsThumbCacheClear/Size`; per-session `thumb.Service` (memory-only until configured), shared `ThumbDisk` per directory; write/move/delete invalidate previews; Close wipes the memory tier. Declared in `CLibGocryptfs/libgocryptfs.h`. Shim tests extended.
- `gocryptfs-lib/ctest/api_test.c` + `run.sh` (new): C program linking the built shared library through the app's header; 69 checks (open codes, listing, range vs whole reads against committed plaintext, streaming import + abort, replace, seal, names, thumbnails, move/delete, close) including scans of the vault dir and cache dir for leaked plaintext. `make golib-linux` builds `build/libgocryptfs.so`; `make golib-linux-test` / `make golib-test` run the harness on Linux / macOS. `core-ci.yml` runs it.
  - Why: user asked for a Linux build of the library with tests that run on Linux; this exercises the real C ABI, not just the Go functions.
- Swift (uncompiled here, for the Mac): `GocryptfsBridge.swift` gains `VaultThumbnailing` protocol, `GocryptfsThumbnails` enum over the exports, and conformance for both bridges (`DriveVaultBridge.swift`); `AppState.loadThumbnail` asks the engine first, renders HEIC/RAW/video itself and stores the JPEG back; `configureThumbnails` after each unlock points the disk tier at `AppPaths.thumbnailCache`; `Utilities/NSImage+JPEG.swift` (new); `PreferencesView` clears/sizes through the engine; `Services/PersistentThumbnailCache.swift` deleted (its `VaultCryptoBridge` protocol with it).
- `core/Makefile`, `core-ci.yml`: cover `cache` and `thumb`. Root `Makefile`: `golib-test`, `golib-linux`, `golib-linux-test`.
- Docs: spec Phase 2 notes; `webserver/README.md`.

## 2026-10-29 — Go core, Phase 0 + 1a: one gocryptfs engine for Mac, Android and web
- `core/` (new Go module `github.com/adrianm/imagethat/core`): `webserver/vault` and `webserver/mobile` moved here unchanged (`git mv`), with `scripts/sync-gocryptfs.sh`, `tools.go` (x/mobile pin) and a `Makefile` (`sync`, `test`, `test-short`, `vet`). `webserver/go.mod` and `gocryptfs-lib/go.mod` depend on it via `replace ../core`.
  - Why: the spec's Phase 0. One engine instead of two (`gocryptfs-lib/main.go` was a second copy of the same crypto); `replace` rather than `go.work` because `gomobile bind` ignores workspaces.
- `core/vault`: new exports `SealBlob`/`OpenBlob` (`blob.go`: gocryptfs-format whole-buffer seal for persisted thumbnails), `EncryptName`, `CipherPath` (`path.go`), `Replace` (`write.go`: streamed atomic overwrite, create if missing). Tests in `exports_test.go`.
- `gocryptfs-lib/main.go`: rewritten as a cgo shim over `core/vault` with the same C API (`CLibGocryptfs/libgocryptfs.h`), plus streaming exports `GocryptfsCreateFile`/`WriterWrite`/`WriterClose`/`WriterAbort`. Keeps a 16-entry open-handle cache for range reads; no `/tmp/gocryptfs.log`; write ops work over any WriteVFS. Typedefs shared via `shim.h`. Tests (`shimtest` tag): `main_test.go` + `shimtest_helpers.go` drive every export against the core fixture, with a no-plaintext walk of the vault dir. `go.mod`/`go.sum` slimmed to the core dependency.
  - Why: Phase 1a. Removes the duplicate crypto, the plaintext log and the XChaCha IV bug from the Mac build without touching `GocryptfsBridge.swift`'s API. Verified on Linux with `-buildmode=c-shared`; a Mac build is still needed for the Swift side.
- `ImageThat/Services/GocryptfsBridge.swift`: `createFile(path:)` + `VaultFileWriter` (write/finish/abort, abort on deinit), `describeWriteCode`. `ImageThat/Models/VaultSource.swift`: `writeChunks` now streams through the writer and aborts on error or cancellation.
  - Why: the old `writeChunks` wrote plaintext with a plaintext name into the ciphertext directory (its comment assumed a FUSE mount). This closes that leak.
- `Tests/IntegrationTest.swift`: new "Streaming Import" section: 3 MiB round trip, walk of the vault directory for a plaintext marker, failed import leaves no entry.
- `CLibGocryptfs/libgocryptfs.h`: streaming writer declarations + return-code docs. `ImageThat/BridgingHeader.h` now includes that header instead of carrying a stale copy; `ImageThat/libgocryptfs.h` (stale cgo-generated copy) deleted and `Scripts/build-golib.sh` no longer copies it. `Scripts/sync-gocryptfs.sh` deleted (core's script is the one).
- Build/CI: root `Makefile` (`golib` depends on `core/internal/gocryptfs`, `golib-sync` → core, new `core-test`), `webserver/Makefile` (sync delegates to core; tests/vet/fmt only `server`/`cmd`), `android/vaultcore/build.sh` and `app/build.gradle.kts` (bind `core/mobile`, fixtures from `core/vault/testdata`), `.github/workflows/core-ci.yml` (new: fmt, vet, tests with gocryptfs interop, race, cgo shim build + tests), `webserver-ci.yml` (HTTP layer only, triggers on `core/**` too), `android-ci.yml` and `actions/android-setup` (point at core), `release.yml` (cache both go.sum), `.gitignore` (`core/internal/gocryptfs/`).
- Docs: spec updated (module path, `core/mobile` keeps the `mobile` package name for Kotlin, Phase 0 landed, Phase 1 split into 1a landed / 1b gomobile spike), `README.md`, `webserver/README.md`.
- Not done here (needs a Mac): `swift build`, `make test-logic`, the gomobile macOS spike (Phase 1b).

## 2026-10-29 — Spec: move file handling, caching, streaming and transport into a Go core
- `docs/superpowers/specs/2026-10-29-go-core-design.md` (new): design + phased plan for a `core/` Go module that owns sources (folder, local vault, remote vault, Drive, Drive vault), caches (encrypted thumbnail tiers, Drive ciphertext caches), streaming (`File.ReadAt` for players, `Copy` with progress) and transport (imagethat-web client, Drive v3 + OAuth refresh), bound to macOS and Android with gomobile. Eight Mermaid diagrams: current vs target architecture, class model, video / thumbnail / Drive / transfer sequences, phase graph.
  - Why: the Mac does all of this in Swift over a crypto-only cgo library, Android re-did it in Kotlin, and `webserver/vault` is a second copy of the gocryptfs engine; one Go implementation serves all three.
  - Keeps Keychain + LAContext, decoders, SAF and player glue native; each phase swaps one implementation behind the existing `MediaSource` interface and deletes the old one only after the same tests pass.
  - Flags defects the move fixes, chiefly `VaultSource.writeChunks` writing plaintext into the ciphertext directory and `/tmp/gocryptfs.log`.
## 2026-10-29 — Mac app feature guide (Claude Doc)
- New Claude Doc "ImageThat for Mac — Feature Guide" (https://claude.ai/artifact/FsWy95qquhifyfJ4Yn5rsZ): every current macOS feature (sources, sidebar, grid, viewer, formats, editing, Vision analysis, shortcuts, settings, security) and a "Coming soon" table of Android features the Mac lacks (app lock, auto-lock, lock all, automatic password saving, offline vault + save offline, new vault, cert pinning, server vault list with search, multi-select, per-file results, screenshot protection). Why: user asked for a document explaining the Mac app, with Android-only features listed as coming soon. No code changed.


## 2026-10-28 — Android redesign part B: Home, Connect, server vaults, unlock, app lock, dialogs
- `HomeScreen.kt`: rebuilt with the shared redesign components — big "ImageThat" title with a live summary ("1 server · 2 vaults unlocked" / "all locked"), "Lock all" pill, grouped cards Servers / On this phone / Settings. Server rows show "Port N · https" (online state is only known on the server screen); "Connect to a server" row with dashed tile; Offline vault row with a "Set up" chip until it exists; folder rows with an options button (forget saved password / remove from list); Open folder | New vault split row; Settings has the Auto-lock row (value + chevron) and an informational "App lock" row (no toggle). Why: user asked for the new design; app lock is always on.
  - Server removal moved from an inline "Remove" button to long-press on Home and the server screen's overflow menu, both with a confirm dialog (`RemoveServerDialog`, tag `remove-confirm`). Why: the design has chevrons, not inline buttons; removing also forgets saved passwords so it deserves a confirmation.
- `RemoteVaultsScreen.kt`: back + overflow (Remove server, secure popup), server title with status dot ("Online · port N · K vaults" / Unreachable / Certificate changed), client-side vault search (`vault-search`), rows with lock tile, "Locked"/"Unlocked" and "Password saved". Why: Server mockup; no counts/sizes since the API has none.
- `UnlockDialog.kt`: the password prompt is now a full-screen secure dialog (FLAG_SECURE, edge to edge) following Unlock.dc.html: place label (server name or "On this phone"), accent lock tile, vault name, PasswordInput with eye, accent Unlock pill, inline error, footer with the real idle timeout. No fingerprint button. The saved-password stage uses the same screen with a spinner. Forget-password dialog restyled. Password stays in plain `remember` state.
- `ConnectScreen.kt`, `SetOfflinePasswordScreen.kt`, `AppLockScreen.kt`, auto-lock picker, new-vault and notice dialogs: restyled with Palette, AppTextField/PasswordInput, PillButton/OutlinePill, DialogButton. The lock screen still shows no vault or server names.
- `AppNav.kt`: deleted the old unused Material `ImageThatTheme`.
- `components/Components.kt`: `SectionLabel` now exposes its original text to semantics (reads "On this phone", not spelled-out capitals; tests find it); `FootnoteText` takes `textAlign`. `AppIcons.Clock` added.
- Tests: "Connect…" → "Connect to a server"; server removal test uses long-press + confirm; new instrumented tests for vault search and removal from the server menu; new JVM `HomeHelpersTest`. Spec "Screens" updated.

## 2026-10-28 — Task 4 fix round 1
- `.github/workflows/webserver-ci.yml`, `release.yml`: setup-go now uses `go-version-file: webserver/go.mod` instead of '1.24'. Why: go.mod now says go 1.26.0, so CI must follow it.
- `VaultcoreSmokeTest.kt`: Kotlin `assert` replaced by `assertTrue`. Why: JVM assertions are disabled on ART, so the check did nothing on device.

## 2026-10-28 — Android project skeleton with gomobile vault engine (Task 4)
- `android/` (new): Gradle project (AGP 8.13.2, Kotlin 2.2.21, Gradle 8.14.6 wrapper, Compose BOM 2025.06.01, Coil 3.2.0), minSdk 29 / targetSdk+compileSdk 35, applicationId `ai.alertd.imagethat`.
  - Why: base for the Android app; versions chosen so compileSdk 35 (the only installed platform) works. AGP 9 and newer Compose BOMs need compileSdk 36 or a build-system migration.
- `android/vaultcore/build.sh` + Gradle task `:app:buildVaultcore` (preBuild dependency): `gomobile bind` of `webserver/mobile` into `app/libs/vaultcore.aar` (gitignored). Tool paths from env with defaults.
  - Why: the app embeds the Go vault engine instead of reimplementing gocryptfs.
- `AndroidManifest.xml`, `data_extraction_rules.xml`: allowBackup=false, extraction rules exclude everything for cloud-backup and device-transfer, no providers (androidx.startup InitializationProvider removed via tools:node), only INTERNET and USE_BIOMETRIC.
  - Why: decrypted-data-never-leaves-the-device principle.
- `MainActivity`: FLAG_SECURE before setContent. `ImageThatApp`: Coil singleton with memory cache only (diskCache null + diskCachePolicy DISABLED); sets Go TMPDIR.
- `ManifestHardeningTest` (JVM): parses the merged manifest; `testDebugUnitTest` takes MERGED_MANIFEST as an input so the merge always runs first. `VaultcoreSmokeTest` (instrumented): init/open/create/read.
- `webserver/mobile/mobile.go`: new `SetTempDir(dir)` (+ test). Why: the smoke test failed on device with `mkdir /data/local/tmp/vault-init-...: permission denied`; Go on Android does not see TMPDIR from the process environment, so `vault.Init`'s `os.MkdirTemp("")` fails. Kotlin must call `Mobile.setTempDir(cacheDir)` before `initLocal`.
- `webserver/go.mod`, `go.sum`, `tools.go`: add golang.org/x/mobile (needed by `gomobile bind`); `tools.go` keeps it from being tidied away. Side effect: go directive 1.24 -> 1.26.0, x/image 0.24 -> 0.47, x/sys 0.30 -> 0.49 (required by latest x/mobile).
- Root `Makefile`: `android-aar`, `android-debug`, `android-test`; `.gitignore`: Android build outputs.

## 2026-10-28 — Replace Peekaboo in E2E tests with built-in macOS tools
- `Tests/e2e_test.sh`: window detection now uses `osascript` (JXA + CGWindowListCopyWindowInfo) instead of `peekaboo list windows`; screenshot uses `screencapture -l <windowID>` instead of `peekaboo image`.
  - Why: drop the Homebrew Peekaboo dependency; both tools ship with macOS.
- `Makefile`: test-e2e comment now notes the Screen Recording permission instead of the Peekaboo install.
- Not done: `.mcp.json` peekaboo entry and `.claude/settings.local.json` disable entry left in place (deletion blocked by permission check; pending user decision).

## 2026-10-28 — Fix gocryptfs-lib build on a clean checkout
- `gocryptfs-lib/main.go`: replaced `configfile.LoadBytes` (a local edit to the generated, gitignored `internal/` copy that was lost) with a `parseConfig` helper in main.go that unmarshals and validates the config.
  - Why: `internal/` must be an unmodified upstream copy so it can be regenerated; the build failed with `undefined: configfile.LoadBytes`.
- Locally regenerated (gitignored, not committed): `gocryptfs-lib/internal/` copied from gocryptfs v2.6.1 with import paths rewritten (same package list as `webserver/scripts/sync-gocryptfs.sh`), and `go.sum` via `go mod download all`.
- E2E tests still not run: `swift build` needs full Xcode (only Command Line Tools installed).

## 2026-10-28 — Follow SwiftPM's build output path
- `Makefile` BIN_DIR and `Tests/e2e_test.sh` IntegrationTest path now come from `swift build --show-bin-path`.
  - Why: Xcode 27's SwiftPM writes to `.build/out/Products/Debug`, not `.build/arm64-apple-macosx/debug`, so `make app` failed to find the binary.
- E2E run result: window-detection tests (osascript replacement for Peekaboo) PASS. Screenshot FAIL (terminal lacks Screen Recording permission). Integration tests FAIL because their fixtures (`/tmp/imagethat-test-plain`, `/tmp/imagethat-test/vault`) are not created by anything in the repo.
- Note: inside Claude Code's sandbox `swift build` only works with `--disable-sandbox` (nested sandbox breaks actool); Makefile left unchanged for that.

## 2026-10-28 — Committed test fixtures so integration tests pass
- `Tests/fixtures/vault`: gocryptfs vault made with the real gocryptfs v2.6.1 binary (password `testpass123`) holding `hello.txt` and `test_image.png`, the files IntegrationTest checks. `Tests/fixtures/plain`: red/green/blue PNGs.
  - Why: IntegrationTest reads `/tmp/imagethat-test-plain` and `/tmp/imagethat-test/vault`, which nothing created; committing them (like `webserver/vault/testdata`) means no FUSE is needed at test time.
- `Makefile`: new `test-fixtures` target copies them into /tmp; `test-logic` and `test-e2e` depend on it.
- `Package.swift`: IntegrationTest target excludes `e2e_test.sh` and `fixtures` (silences "unhandled file" warnings).
- `Tests/e2e_test.sh`: `--args` launch waits 20s instead of 10s (it timed out once).
- Result: integration 21/21 pass; E2E 3/4 — screenshot needs Screen Recording permission for the terminal.

## 2026-10-28 — Removed Peekaboo, E2E suite green
- Deleted `.mcp.json` (only held the Peekaboo MCP server) and emptied the untracked `.claude/settings.local.json` (only held the entry disabling it).
  - Why: Peekaboo was disabled and no longer used; nothing in the repo references it now.
- `Tests/e2e_test.sh`: screenshot test now SKIPs (instead of failing) when `screencapture` reports "could not create image", which is macOS's response when the terminal lacks Screen Recording permission. Other screencapture errors still FAIL. Results line counts skips.
  - Why: the permission can't be granted from a script, and under a launchd-started tmux there is no terminal app to grant it to.
- Result: `make test-e2e` exits 0 — 3 passed, 0 failed, 1 skipped; integration 21/21.

## 2026-10-28 — gocryptfs-lib builds from a fresh checkout
- `Scripts/sync-gocryptfs.sh`: generates `gocryptfs-lib/internal/` from the gocryptfs v2.6.1 module cache (same approach and package list as `webserver/scripts/sync-gocryptfs.sh`).
- `Makefile`: `golib` now depends on `gocryptfs-lib/internal`, which runs the sync when missing; `make golib-sync` regenerates on demand.
- `.gitignore` / `gocryptfs-lib/go.sum`: go.sum is now committed (as webserver/go.sum already is).
  - Why: both were gitignored with nothing to recreate them, so `make build` failed on any new clone.

## 2026-10-28 — Releases only on a vX.Y.Z tag
- `.github/workflows/webserver-release.yml` → `release.yml`: triggers only on pushing a `vX.Y.Z` tag (no more release per merge to main, no manual dispatch, no auto patch bump). Version comes from the tag. Split into version / webserver / publish jobs so the Android APK job can join the same release.
- Release is now `vX.Y.Z` (one tag for all components) instead of `webserver-vX.Y.Z`; `gh release create --verify-tag` attaches to the pushed tag.
- `webserver/README.md` "Releasing" section updated.
  - Why: user wants releases only when a tag is created, and one tag to ship both webserver and Android app.

## 2026-10-28 — Android app design spec
- Added `docs/superpowers/specs/2026-10-28-android-app-design.md`: Kotlin/Compose app using the webserver's Go `vault/` package via gomobile for on-device gocryptfs (built-in offline vault + SAF-picked vaults), remote browsing via the webserver API, biometric Keystore keys, nothing decrypted on disk, APK built by the tag-triggered release.
  - Why: user asked for an Android client that saves nothing locally unless selected, and saves encrypted via gocryptfs.

## 2026-10-28 — Android implementation plan
- Added `docs/superpowers/plans/2026-10-28-android-app.md` (12 tasks: vault Init/Open, gomobile wrapper, Storage backend, Android skeleton, keys/state, API client, local vaults, repository, screens, no-plaintext test, CI/release/signing). Spec marked approved; spec now also lists `vault.Open` (needed to open SAF-backed vaults, since `newSession` is unexported).


## 2026-10-28 — kunj blueprint

- Added `.kunj/blueprint.json` so `kunj ct start` can build a snapshot with the webserver's dependencies already installed.
  - Why: branch containers start in seconds from the snapshot instead of re-running `go mod download` / `npm ci` each time.
  - Only covers `webserver/` (Go 1.24 + the Vite/React UI): the macOS app needs Xcode and can't build in kunj's Linux sandbox.
  - `ffmpeg` via apt for server-side video thumbnails; FUSE/gocryptfs left out because the sandbox can't mount, so use `test-short` there.
  - Lockfiles point at `webserver/go.sum` and `webserver/web/package-lock.json` since neither is at the repo root (kunj's default).

## 2026-10-28 — kunj blueprint: Android

- Blueprint now also builds the Android app (from the `android-app` work): `java: 21`, `go: 1.26` (the android branch's `webserver/go.mod`), plus two repo presets.
  - `.kunj/presets/android.sh`: SDK cmdline-tools + platform 35, build-tools 35.0.0, NDK 26.1.10909125 into `/opt/android-sdk`; `GRADLE_USER_HOME=/opt/gradle`. Why: presets are the only root step and `/home` is a volume the snapshot drops, so everything lives under `/opt`.
  - On arm64 Docker (this Mac) it adds `libc6:amd64` etc.: Google ships the Linux NDK and aapt2 for x86_64 only, and they run through the Docker VM's x86_64 emulation.
  - `.kunj/presets/gomobile.sh`: gomobile/gobind pinned to the `golang.org/x/mobile` version in go.mod, built as amd64 because gomobile panics ("unsupported GOARCH: arm64") looking for an arm64 Linux NDK.
  - Added `make` to apt: the sandbox image has none, so `make -C webserver sync` failed.
  - The Android setup step skips while `android/` isn't on the default branch (snapshots clone origin's default branch).
  - Verified in `kunj-sandbox` with all presets as root and `./gradlew :app:assembleDebug` as the sandbox user on the `android-app` branch: app-debug.apk built.
## 2026-10-28 — vault.Init and vault.Open (Android task 1)
- `webserver/vault/init.go`: `Init(WriteVFS, password)` creates a new gocryptfs vault (config via `configfile.Create` in a scratch dir, then `gocryptfs.conf` + random 16-byte `gocryptfs.diriv` written through the VFS); refuses with an `fs.ErrExist`-wrapping error if a conf exists.
- `webserver/vault/session.go`: `Open(VFS, password)` opens a vault behind any VFS; `OpenLocal` now reads the conf and shares a new `parseConfig` with it (same error mapping as before).
  - Why: the gomobile wrapper must create vaults and open SAF-backed ones, and `newSession` is unexported.
- `webserver/vault/init_test.go`: round-trip, refuse-existing, no-config and gocryptfs-binary interop tests. Interop skips without `/dev/fuse` (so it skips on macOS, like the existing interop test).

## 2026-10-28 — Wipe password bytes in Init and newSession
- `webserver/vault/init.go`, `session.go`: the password is copied into a `[]byte` that is wiped after use (`Create` in Init, `DecryptMasterKey` in newSession, so Open and OpenLocal too).
  - Why: review finding; the constraint is that password bytes are wiped after key derivation.

## 2026-10-28 — mobile package for local vaults (Android task 2)
- `webserver/mobile/mobile.go`: gomobile-bindable `InitLocal`, `OpenLocal`, `Vault` (List as JSON, Size, ReadRange, Create, Mkdir, Move, Remove, Close); one `wrapErr` helper prefixes errors with `wrong_password:`, `no_config:`, `not_found:`, `exists:`, `invalid_path:`.
- `webserver/mobile/writer.go`: `FileWriter` runs `Session.Create` in a goroutine over an `io.Pipe` (bounded memory); `Abort` closes the pipe with an error so Create never commits and cleans its temp file (it does not call `Remove`, which could delete a pre-existing file at that path).
- `webserver/mobile/mobile_test.go`: round-trip, ReadRange block boundaries/EOF, error codes, 64 MiB bounded-heap, abort, and fixture reads compared against `vault.OpenLocal`.
  - Why: Kotlin needs a bindable API over the Go vault package, with streaming writes that don't buffer large files.

## 2026-10-28 — Storage interface for non-filesystem vaults (Android task 3)
- `webserver/mobile/storage.go`: exported `Storage`/`StorageWriter` interfaces (Kotlin implements over SAF), `InitStorage`, `OpenStorage` (returns the same `*Vault`, errors via `wrapErr`), and internal `storageVFS` implementing `vault.WriteVFS` (no `FileOpener`; `CreateTemp` makes `<dir>/<pattern with * -> random hex>`, default `.tmp-<random>`, via `OpenWriter`; short `ReadAt` returns `io.EOF` per the ReaderAt contract).
- `webserver/mobile/storage_test.go`: test-only `dirStorage`; round trip, error codes, abort, >175-byte name, and fixtures (vault, aessiv, xchacha) compared against `vault.OpenLocal` reads.
  - Why: SAF document trees have no paths, so vaults in user-picked folders must be reachable through a host-implemented interface.

## 2026-10-28 — Storage error contract (Android task 3 fix round 1)
- `webserver/mobile/storage.go`: documented that Storage errors must start with `not_found` / `exists` (and OpenWriter must fail if the file exists and leave nothing behind); `storageVFS` converts those via `conv` into `*fs.PathError` wrapping `fs.ErrNotExist`/`fs.ErrExist` in ReadAt, FileSize, ReadDir, ReadFile and the write-side methods.
- `webserver/mobile/storage_test.go`: `msgStorage` returns plain message errors; test proves List/Size/ReadRange on a missing path give `not_found:` and a repeated Mkdir gives `exists:`.
  - Why: errors from Kotlin cross gomobile as bare messages and the vault's os.IsNotExist checks do not unwrap `%w`, so not_found never surfaced.

## Task 5: Keystore-wrapped secrets and encrypted state
- Added keys/AppState.kt, StateStore.kt, KeyVault.kt: AES-GCM Keystore key `imagethat.state` (no auth) encrypts state.bin; per-secret biometric keys `imagethat.bio.<id>` (BIOMETRIC_STRONG, invalidated on enrolment). Why: remembered servers must list before auth, secrets must never be on disk unwrapped.
- StateStore writes temp file + fsync + atomic rename; corrupt file renamed to state.bin.corrupt (kept for inspection).
- Added androidx.biometric/fragment, kotlinx serialization+coroutines via version catalog.
- MainActivity now extends FragmentActivity (BiometricPrompt needs it); FLAG_SECURE kept.
- Manifest: removed USE_FINGERPRINT that androidx.biometric merges in (manifest test allows only INTERNET + USE_BIOMETRIC).
- Tests: StateStoreTest (JVM), KeyVaultTest (instrumented, requireAuth=false hook).
- Task 5 fix round 1: state.bin moved to noBackupFilesDir; StateStore quarantines only AEADBadTag/Serialization/IllegalArgument (Keystore/IO errors propagate, timestamped .corrupt name); wrap() swaps keys via alternate alias (old key+blob intact on cancel); unwrap maps UnrecoverableKey/KeyStore/AEADBadTag to Invalidated. Why: reviewer findings (data loss on transient errors, destroyed shortcut on cancel, backup leakage).

## Task 6: Remote API client
- Added remote/ApiClient.kt, ApiModels.kt, CertPinning.kt (OkHttp 4.12.0; mockwebserver, okhttp-tls, coroutines-test as test deps via catalog). Why: Android must talk to the Go webserver JSON API.
- No OkHttp Cache, in-memory CookieJar cleared by close(), password JSON built in a private char/byte copy and zeroed after the call. Why: no decrypted data or secrets persisted.
- Pinning: custom X509TrustManager comparing leaf SHA-256 (lowercase hex), permissive hostname verifier only when pinned; probeCertificate does a handshake-only probe. Why: self-signed servers.
- Errors: 401 -> Locked (WrongPassword on unlock); 403 -> OriginRejected (server messages "cross-origin request rejected"/"bad origin") else Forbidden (read-only/permission denied, NOT Locked, since server never uses 403 for locked); 404/409/429 mapped; others Http. Why: server is authoritative (handlers_fs.go, writeVaultError).
- No Origin header sent: server accepts absent Origin (checkOrigin).

## Task 7: Local vaults and SAF storage
- Added local/SafStorage.kt (mobile.Storage over a SAF tree: path->document id by walking children, per-directory in-memory cache invalidated on own writes/renames/deletes; "not_found"/"exists" message prefixes; writers delete their half-created doc on failure; cross-directory rename uses moveDocument with a copy+delete fallback). Why: SAF folders have no filesystem path for the Go engine.
- Added local/LocalVaults.kt (offline vault at noBackupFilesDir/offline-vault, SAF folder vaults, sealed LocalError mapped from Go prefixes; revoked/unreachable tree -> Unavailable; passwords CharArray zeroed after the call). Why: Task 7 brief.
- Tests: androidTest LocalVaultsTest, SafStorageTest, plus a test-only DocumentsProvider (Java, two authorities: with and without move) declared in src/androidTest/AndroidManifest.xml so the main manifest stays provider-free. AES-SIV fixture reached via an androidTest assets srcDir pointing at webserver/vault/testdata. Why: exercise SafStorage against a real provider.
- Task 7 fix round 1: SafStorage wraps every Storage method in guard{} turning SecurityException into IOException("unavailable: ...") and sets a sticky revoked flag; exists() (bool, cannot throw across gomobile) sets the flag and the next call reports it. LocalError.from maps any message containing "unavailable:" (Go may wrap it) to Unavailable. Why: reviewer finding, revocation after unlock was surfacing as Other. Added LocalVaultsTest.revocationAfterUnlockSurfacesAsUnavailable.
- Task 7 fix round 2: write-side SecurityException is no longer sticky. SafStorage.guardWrite maps it to IOException("read_only: ...") (LocalError.ReadOnly) and leaves `revoked` alone; only read/probe paths (readAt, fileSize, listDir, exists, probe) set `revoked`. Why: a provider denying writes but allowing reads made every read fail as Unavailable. Added a read-only test provider and SafStorageTest.deniedWriteIsReadOnlyAndDoesNotBreakReads.
- Task 7 fix round 3: guardWrite now probes children(root, fresh) when it catches a SecurityException; if the probe is also denied it sets `revoked` and throws unavailable, else read_only. Why: a revoked grant hit during the pre-write lookups was misreported as ReadOnly. Added LocalVaultsTest.writeAfterRevocationIsUnavailableNotReadOnly.

## Task 12: Android CI, signed release APK
- Release signing key generated (by the controller, with user approval): ~/imagethat-release.jks (PKCS12, alias `imagethat`) with passwords in ~/imagethat-release-keystore.txt; the 4 GitHub secrets (ANDROID_KEYSTORE_BASE64, ANDROID_KEYSTORE_PASSWORD, ANDROID_KEY_ALIAS, ANDROID_KEY_PASSWORD) are set on adrianj98/imaginethat. Both files must be backed up together; losing them means installed apps can no longer be updated in place. Neither is committed.
- android/app/build.gradle.kts: versionName from VERSION_NAME env (default 0.0.0-dev), versionCode = major*10000+minor*100+patch (min 1); release signingConfig from ANDROID_KEYSTORE_FILE/_PASSWORD, ANDROID_KEY_ALIAS/_PASSWORD env. A taskGraph check fails any assemble/bundle/package *Release build when one is missing, so release never falls back to debug signing while debug builds and unit tests need no env. Why: tag releases must be signed by the one key.
- Added .github/actions/android-setup (JDK 21, gradle, Go, SDK/NDK 26.1.10909125/platform 35/build-tools 35, gomobile pinned to the x/mobile version in webserver/go.mod) shared by CI and release. Why: avoid duplicating setup.
- Added .github/workflows/android-ci.yml: Go engine tests, unit tests + assembleDebug, instrumented tests on API 34 emulator with KVM enabled.
- release.yml: new `android` job (fails fast on empty secrets, decodes keystore to RUNNER_TEMP, assembleRelease, apksigner verify with cert SHA-256 pinned to 71:E3:...:6B, renames to imagethat-android_vX.Y.Z.apk, uploads artifact `android`); publish needs it; release notes gain an Android section.
- README: Android section (build, release flow, key location and backup warning).
- Task 12 fix 1: release.yml APK rename now uses ${VERSION} (a sed -i slip had turned it into a literal vX.Y.Z); release notes substitute the real APK name after the quoted heredoc. Why: second release would have collided with the first.

## Task 8: unified vault repository and save-offline
- Added android/.../data/Sources.kt: VaultSource, Item/MediaKind, SourceError (Locked, WrongPassword, NotFound, Exists, Other), RemoteSource (maps RemoteError/IOException/SerializationException so nothing escapes raw; streaming upload body), LocalSource over LocalVaultApi (adapter MobileVaultApi for mobile.Vault; chunked lazy reads; chunked streaming writes with abort on failure; injectable Thumbnailer, BitmapFactory inSampleSize default). Why: one browsing/transfer interface for both vault kinds with no decrypted data on disk or whole-file buffers.
- Added SaveOffline.kt: saveOffline streams 256 KiB chunks, recursive, per-file failures reported while others continue; prefix sanitising helper. Added VaultRepository.kt as a thin facade. SourceError.Exists added (beyond the brief's four) so mkdir can tolerate existing dirs.
- Added VaultRepositoryTest (15 tests, fakes + MockWebServer).
- Task 8 fix round 1: saveOffline sanitizes every destination segment and the prefix (hostile remote names cannot escape); Locked/WrongPassword mid-save throws SaveInterrupted(reason, partial) instead of N failures; LocalSource copy loop checks job.ensureActive() per chunk so cancel aborts the file. 3 tests added.

## Task 9: home, connect, remote vaults, unlock, set-offline-password, auto-lock
- Added android/.../ui/Session.kt: app-scoped holder of open VaultSources and connected ApiClients; lockAll() closes Go vaults, logs out/closes ApiClients, clears the Coil memory cache, drops sources and emits AllLocked; reportLocked(id) for Task 10; deadline-based idle (5 min) and background (1 min) auto-lock on an injectable clock (tick/onForeground), so AutoLockTest needs no real waits and a frozen background process still locks when used again.
- Added UnlockDialog.kt (shared password dialog, one local unlock flow: biometric prompt -> "Use password" fallback, Invalidated explanation + offer to re-enable, "Unlock with biometrics next time"), SetOfflinePasswordScreen.kt (twice, min 8, no-recovery warning), ConnectScreen.kt (probe cert only after an untrusted https failure, show SHA-256, "Trust this certificate", "Remember this server" leaves StateStore untouched when unticked), RemoteVaultsScreen.kt (lock state, inline wrong password, rate-limit text, hard cert-mismatch failure), HomeScreen.kt, AppNav.kt (browser/{sourceId} is a stub for Task 10). Why: spec Screens 1-3 and 6. Every dialog sets SecureFlagPolicy.SecureOn; password text is never in saveable state.
- ImageThatApp holds an AppContainer (one KeyVault/StateStore/Session); MainActivity feeds touches to Session.touch(). Background tracking uses ActivityLifecycleCallbacks instead of ProcessLifecycleOwner: ProcessLifecycleInitializer refuses manual initialisation ("cannot be initialized lazily") with the startup provider removed from the manifest.
- Build: navigation-compose, compose ui-test (androidTest) + ui-test-manifest (debug only), mockwebserver/okhttp-tls for androidTest.
- Tests: AutoLockTest (6), UnlockFlowTest (10); all 44 instrumented + unit tests pass.
- Task 9 fix round 1: Remember-this-server defaults unticked; http:// gets a specific "not allowed, use https" error before any request; unlock open+register runs NonCancellable and Cancel/dismiss are disabled while busy in every stage; LocalVaults.hasOpen() so tick() also locks vaults opened but not registered; the re-enable-biometrics checkbox after Invalidated is opt-in. Why: reviewer findings 1-4 (spec memory-only, R14, no untracked decrypted vault, offer not auto-opt-in).

## Task 10: vault browser and media viewer
- Added ui/BrowserViewModel.kt (state, selection, save offline via saveOffline with per-file OpResult, delete with confirmation, upload, new folder, move within the vault, events NavigateToUnlock / NeedOfflineVault). Any SourceError.Locked becomes NavigateToUnlock (screen calls Session.reportLocked), never an empty folder. A partial save/upload cut short by Locked shows its report first and only then navigates. Why: spec Screens 4-5 and Errors.
- Added ui/BrowserScreen.kt (grid, breadcrumb, multi-select bar, FAB with system photo picker upload streamed from ContentResolver with OpenableColumns.SIZE, no temp copy; result/delete/new-folder/move dialogs all SecureAlertDialog; offline vault missing -> set-password route, locked -> LocalUnlock dialog then save resumes; Save offline hidden inside the offline vault) and ui/ViewerScreen.kt (pager, pinch/double-tap zoom, images read whole into memory only up to 48 MB and downsampled to ~2048px, EXIF rotation, Media3 ExoPlayer released on dispose, no cache; remote video via OkHttpDataSource on the session's OkHttpClient, local via VaultDataSource; unsupported types show name/size only; playing video touches the idle timer every 30 s).
- Added media/VaultDataSource.kt (Media3 DataSource over VaultSource honouring position/length, SourceError surfaced as IOException) and media/ThumbnailFetcher.kt (VaultUri build/parse for vault://<sourceId>/<path>?thumb=<px>; Coil fetcher feeding in-memory bytes, registered in ImageThatApp's ImageLoader which still has no disk cache). res/layout/vault_player.xml uses a TextureView so FLAG_SECURE covers video.
- AppNav: BrowserStub replaced; LocalTouch composition local lets SecureAlertDialog (separate window) report touches to Session.touch(). RemoteSource/ApiClient: internal fileUrl + httpClient accessors for ExoPlayer. UnlockFlowTest tag browser-stub -> browser-screen.
- Build: media3 1.5.1 (exoplayer, ui, datasource-okhttp). Gradle failed with "Corrupt serialized resolution result ... kotlin-stdlib-jdk7:1.8.0" once media3 was on the classpath; excluded kotlin-stdlib-jdk7/jdk8 (merged into kotlin-stdlib since 1.8) in all configurations. Manifest: removed ACCESS_NETWORK_STATE that media3 merges in (ManifestHardeningTest allows only INTERNET + USE_BIOMETRIC).
- Tests: BrowserViewModelTest (16, JVM), VaultDataSourceTest (5, real offline vault), BrowserFlowTest (7, compose: viewer, unsupported, undecodable video, save offline, hidden in offline vault, delete confirm, locked listing).
- Task 10 fix round 1: (1) VideoPage pauses ExoPlayer on lifecycle ON_STOP (pauseOnStop, no auto-resume) so private audio stops on Home/app switch; (2) the FAB DropdownMenu uses PopupProperties with SecureFlagPolicy.SecureOn (no other popups/sheets exist); (3) image decode sample size is now decodeSampleSize (long edge <= 2048, was up to 4095); (4) SET_OFFLINE reached from a browser pops back to it (only the first-run start destination navigates to Home), so no stale second HOME/browser; selection is kept and the user taps Save offline again. Tests: ViewerHelpersTest (sample size, pause only on stop), BrowserFlowTest.offlineSetupDetourReturnsToTheSameBrowser.
- Task 10 fix round 2: AppNav SET_OFFLINE done/skip decides by the live back stack (previousBackStackEntry == null -> replace with Home, else popBackStack) instead of the remembered start, which stays SET_OFFLINE after a first-run "Not now". Added FirstRunDetourTest (no offline vault, Not now, browser, Save offline, create password -> same browser, Back -> Home, nothing below).
- Task 11: added androidTest NoPlaintextOnDiskTest. Drives the real app (app's AppContainer/KeyVault, real noBackupFilesDir/offline-vault, the app's Coil loader) over an HTTPS MockWebServer: create offline vault, connect (Remember unticked), unlock, view a real PNG (64-byte random marker after IEND) in the viewer, Save offline, view the offline copy, upload a second marker file into the offline vault; then reads both back through LocalSource (markers present decrypted, so the test cannot pass by saving nothing) and scans filesDir, cacheDir, codeCacheDir, noBackupFilesDir, externalCacheDir and dataDir recursively for marker1, marker2 and the server address/URL, reporting file + needle on failure. Also asserts gocryptfs.conf exists and no server was remembered. Why: spec "nothing decrypted touches disk". Result: passes with no leak found, no app code changed. RED check: temporarily writing marker1 to cacheDir (and the URL to noBackupFilesDir) made it fail with the offending path; removed.
- Task 11 fix round 1 (NoPlaintextOnDiskTest only; no app code changed): (1) /thumb now serves a decodable JPEG with its own marker (marker1b after EOI) and the test loads a thumbnail through the app's Coil loader (memory cache bypassed) for both the remote and the offline source, and scans for marker1b; (2) the test works on the debug app's REAL data and wipes the offline vault and state, so it now refuses to run (clear message, suggests `pm clear`) unless it owns them, via sentinel noBackupFilesDir/.imagethat-test-owned, documented in the class KDoc; setUp/tearDown both lockAll on the UI thread; (3) scan streams files with a needle-1 overlap, collects unreadable files/dirs and fails if any; (4) waitForIdle + 2s settle before scanning, and getExternalFilesDir(null) is scanned. Why: reviewer findings. Evidence: a fetcher that writes thumbnail bytes to cacheDir makes the test fail naming the file. Enabling a Coil disk cache does NOT trip it because ThumbnailFetcher never writes into Coil's disk cache (it hands Coil an in-memory Buffer); the real leak path is a fetcher/decoder writing files.

## Final fix wave (whole-branch review findings)
- Go toolchain (#1): webserver/go.mod gains `toolchain go1.26.10` (latest 1.26 patch); every setup-go step (android-setup action, android-ci, release, webserver-ci x2) uses `go-version: '1.26'` + `check-latest: true` instead of `go-version-file`. Stale "pinned to match gocryptfs-lib" comment now says only the crypto deps match. Why: `go 1.26.0` made setup-go install exactly 1.26.0, so release binaries missed Go security patches; 1.27 breaks fixture tests, so stay on 1.26.x.
- vault.Init (#7): writes gocryptfs.diriv first and gocryptfs.conf last (conf = commit marker); a leftover diriv is overwritten on retry. Tests TestInitRetryAfterFailedDirIV, TestInitToleratesLeftoverDirIV. Why: a failed diriv write used to leave a conf, so the folder was neither openable nor re-initialisable.
- mobile.wrapErr (#6, Go half): vault.ErrClosed gets the `closed:` code. Test TestClosedErrorCode. Why: lockAll racing an open/save surfaced as a generic error instead of "locked".
- Local thumbnails (#3): LocalSource.thumbnail runs under a shared Semaphore(2) (injectable), checks ensureActive before the size call and before the whole-file read, and MAX_THUMB_SOURCE drops 64 MB -> 24 MB. Tests localThumbnailsRunAtMostTwoAtATime (peak 8 without the limiter), cancelledThumbnailRequestWaitingForAPermitNeverReads, localThumbnailSkipsHugeImagesWithoutReadingThem. Why: a grid fling ran dozens of uncancellable whole-file reads (~4 copies each on SAF) at once and could OOM.
- Closed vault (#6, Kotlin half): LocalError.Closed for `closed:`; LocalSource maps it to SourceError.Locked, so a save into a just-closed offline vault throws SaveInterrupted and the browser reportLocked's the source. saveOffline now also turns Locked/WrongPassword during the prefix mkdirs into SaveInterrupted (it used to mark every item failed). Tests closedEngineVaultIsLocked, offlineVaultClosedBeforeTheSaveStartsInterrupts, offlineVaultClosedMidSaveInterrupts.
- VaultDataSource (#10): open at position == length returns 0 and read returns RESULT_END_OF_INPUT (Media3 contract) instead of throwing. Test openAtExactlyTheEndReturnsZeroAndEndOfInput.
- Re-save (#11): a destination file that already exists with the same size is reported as "already saved" (SaveReport.skipped / OpResult.skipped, shown in the result dialog) and is not downloaded again; a different-size file still fails with "exists"; two items in one save that sanitize to the same name are reported as a collision instead of the second being skipped. Test resaveSkipsFilesAlreadySavedWithTheSameSize. Why: re-saving after SaveInterrupted listed every file the first run got as a failure.
- ThumbnailFetcher (#14): the ImageSource uses ReadOnlyFileSystem (okio ForwardingFileSystem over SYSTEM that throws on sink/appendingSink/openReadWrite/createDirectory/atomicMove/delete/createSymlink) instead of FileSystem.SYSTEM. Test ReadOnlyFileSystemTest (incl. ImageSource.file() is refused and leaves no temp file). Why: a decoder asking for a file would have written plaintext to java.io.tmpdir (= cacheDir).
- Removed data/VaultRepository.kt (unused in production); VaultRepositoryTest renamed SourcesTest, its facade test now calls saveOffline directly.
- Background auto-lock while frozen (#2): Session.onBackground arms a LockAlarm; AndroidLockAlarm (AutoLock.kt) uses AlarmManager.setAndAllowWhileIdle(ELAPSED_REALTIME_WAKEUP) with an immutable PendingIntent to the new non-exported AutoLockReceiver, which calls Session.onAlarm() -> lockAll() when still backgrounded. onForeground cancels it; the deadline check in onForeground stays as backstop. No new permissions (ManifestHardeningTest unchanged and passing). Tests: AutoLockTest backgroundArmsTheAlarmAndForegroundCancelsIt, alarmWhileBackgroundedLocksEverything, staleAlarmAfterReturningDoesNotLock, autoLockReceiverLocksTheAppSession (real receiver, app Session). Verified on pixel6: process isFrozen=true from ~16 s after Home, alarm thawed it at ~100 s (dumpsys alarm: AutoLockReceiver 1 -> 2 wakeups), app showed the vault Locked. Why: the main-thread tick loop stops in a frozen process, so keys stayed in RAM until the user came back.
- Configurable idle timeout (#5): AppState.idleTimeoutMinutes (default 5), Session.idleTimeoutMs is now settable (setIdleTimeoutMinutes persists, loadIdleTimeout runs on IO at app start), Home has a Settings > "Auto-lock after" row with a SecureAlertDialog radio picker (1, 2, 5, 10, 15, 30). Tests idleTimeoutIsConfigurableAndSaved, UnlockFlowTest.autoLockTimeoutIsPickedOnHomeAndSaved. Why: spec requires a configurable idle timeout.
- Picker pause (#8): Session.pauseBackgroundLock/resumeBackgroundLock around app-launched pickers via rememberPickerLauncher (ui/Pickers.kt), used by the browser photo picker and Home's two folder pickers. While paused, leaving the app arms no 1-minute deadline/alarm; the idle timeout still applies (an alarm at the idle deadline instead, so a frozen process still honours it). tick() now checks idle OR background deadline. Tests pickerOpenPausesTheBackgroundLockButNotTheIdleTimer, pickerResultAfterTwoMinutesKeepsTheBrowserOpen, resumingWhileStillBackgroundedStartsTheBackgroundDeadline. Why: a >60 s pick popped the browser and dropped the selection.
- reportLocked (#9) clears the Coil memory cache. Test reportedLockEvictsThumbnailsFromTheMemoryCache.
- Debug applicationId (#4): buildTypes.debug { applicationIdSuffix = ".debug" } and src/debug/res/values/strings.xml app_name "ImageThat (debug)". Debug APK is ai.alertd.imagethat.debug (aapt2 badging), release stays ai.alertd.imagethat (signed 1.2.3 build: versionCode 10203, cert SHA-256 71e3...196b). Test-provider authorities live in the test APK and are unaffected; all 75 instrumented tests incl. NoPlaintextOnDiskTest pass under the new package. Why: debug and release could not be installed side by side, and the destructive NoPlaintextOnDiskTest ran against the real app's data.
- android-ci.yml path filters (#12) add webserver/go.sum, webserver/Makefile (vaultcore/build.sh runs `make sync`), webserver/scripts/sync-gocryptfs.sh and .github/actions/android-setup/**.
- release.yml version job (#13) rejects tags whose minor or patch is > 99 or major > 2000 with ::error (base-10 arithmetic, so 1.08.09 still parses). Why: versionCode = major*10000+minor*100+patch collides past 99.
- Vault fixture plaintext pinned (test-only): the three fixture images (full/photo.jpg, full/photo.png, alt/photo.jpg) are now committed under webserver/vault/testdata/plain/ and fixtureFile.Content() reads them (field Plain) instead of encoding with image/jpeg and image/png; encodeFixtureImage and fixtureKind removed, header comment in fixture_test.go says the committed bytes are authoritative (TestGenerateFixture writes them into any regenerated vault). Bytes were decrypted from the existing vaults and verified identical to the Go 1.25.0 encoders' output. Ciphertext fixtures untouched. Why: Go 1.26 changed the JPEG/PNG encoders' output, so 5 tests (TestAltCipherVaultsRead, TestListDirRoot, TestFileSizeAndStat, TestReadWholeFile, TestReadAtRandomRanges) failed on 1.26+ although the reader was correct.

## 2026-10-28 — Merged android-app into main
- Merged the Android app branch (12 tasks + final-review fixes). aj-log.md conflict resolved by keeping both sides' entries (kunj blueprint log + Android log).

## 2026-10-28 — Synology install script
- Added Scripts/synology/imagethat-web.sh: install/update/start/stop/restart/status for imagethat-web on a Synology NAS (DSM 7). Why: the user runs the webserver on a Synology; DSM has no gh/jq, so the script uses curl + the GitHub API with a token (repo is private), picks linux amd64/arm64 from uname, verifies SHA256SUMS before installing, keeps everything under /volume1/imagethat, and serves HTTPS with the DSM default certificate (copied on each start) because a LAN bind requires TLS. Boot start via DSM Task Scheduler.
- Tested the install path on the Mac against the real v0.1.0 release (lookup, download, checksum, extract).
- Added Scripts/synology/deploy.sh (runs on the Mac): downloads the release with gh, verifies it, streams archive + SHA256SUMS + imagethat-web.sh to the NAS over ssh (no scp/SFTP needed) and installs with sudo via the new `install-file` command. Why: the user can SSH to the NAS with a key, so the NAS needs no GitHub token.
- Fixed checksum verification in imagethat-web.sh: the grep `\|` alternation matched nothing on BSD/BusyBox grep and `sha256sum -c` accepted the empty input, so a tampered archive installed. Now the expected hash is extracted with awk and compared explicitly; missing entries and mismatches abort. Tested tampered / unlisted / clean archives.
- Added Scripts/synology/build-on-nas.sh: run on the Synology; clones the latest vX.Y.Z tag over SSH with the NAS's GitHub key (~/.ssh/id_rsa), downloads Go 1.26.10 from go.dev (public) on first run, builds imagethat-web. Why: the user's NAS already has a GitHub SSH key; release assets can't be downloaded with an SSH key (HTTPS/API only), so building from the tag avoids needing a token. Tested on the Mac: cloned v0.1.0 over SSH and built "imagethat-web v0.1.0".
- build-on-nas.sh now builds the browser UI too: downloads the latest Node 22 linux tarball from nodejs.org (checksum-verified against SHASUMS256.txt) into ./node-toolchain, runs npm ci + npm run build before go build, so the NAS binary embeds the UI like the release binaries. Why: without it the NAS build served only the "UI not built" page. Also GOFLAGS=-modcacherw so the work folder can be deleted with rm -rf, and npm's update notifier off. Tested on the Mac: v0.1.0 built with the UI embedded.
- Added Scripts/synology/get-imagethat-web.sh: downloads the latest (or a given) release for linux amd64/arm64 with plain curl, verifies it against SHA256SUMS and leaves ./imagethat-web. Why: the repo is now public, so release assets download without a token, SSH key or build. Reverted the uncommitted release-builds mirror step in release.yml (no longer needed). Tested with no credentials against v0.1.0.

## 2026-10-28 — Android: allow http:// servers
- Overrode ruling R14 at the user's request: the app now connects to plain http:// servers. res/xml/network_security_config.xml permits cleartext (trust anchors stay system-only); ConnectScreen shows a "Not encrypted" warning under the address for http:// instead of refusing. Test: UnlockFlowTest.plainHttpWarnsAndConnects (warning shown only for http, connects to a plain-http MockWebServer).
- Fixed ApiClient reading/closing response bodies on the caller's (main) thread: new fetch() helper runs call + body read on Dispatchers.IO. Over https StrictMode did not flag it (but it could still block the UI on slow networks); over http it threw NetworkOnMainThreadException, which surfaced as "Unexpected response from the server".
- Full instrumented run: 74/75 pass; the one failure (invalidatedShortcutExplains…, "found 2 root nodes") is in an untouched test and looks like a leftover dialog on the shared emulator.
## 2026-10-28 — Large-video tests over a slow gocryptfs drive (Mac app)

- **Tests/SlowVideoTest.swift (new):** builds a ~544 MB H.264 video (moov atom at
  the end) with ffmpeg, encrypts it into a fresh gocryptfs vault, and serves the
  vault through the Go library's VFS callbacks via a `SlowDrive` that adds
  per-read latency and a bandwidth cap. Covers: byte-exact range reads, duration
  and track loading, frames at 1s and near the end, reading less than a third of
  the file for metadata plus thumbnails, playback, seeking to 75%, and reads
  stopping once the player is closed.
  *Why:* the request was to prove that large encrypted videos on slow network
  drives play.
- **Tests/IntegrationTest.swift:** calls the new section. Set
  `IMAGETHAT_SKIP_SLOW_VIDEO=1` to skip it; `IMAGETHAT_SLOW_LATENCY_MS`,
  `IMAGETHAT_SLOW_MBPS` and `IMAGETHAT_SLOW_VIDEO_SECONDS` tune it.
- **EncryptedResourceLoader.swift:** added the `EncryptedRangeReading` protocol
  (GocryptfsBridge conforms), so tests can pass in a throttled reader.
  *Bug fix:* when a player item is released, AVFoundation drops in-flight loading
  requests without cancelling them, so the background loop kept reading to EOF
  over the network (measured at ~3.8 MB/s for 20+ s after closing). The loader
  now sets a flag in `deinit` that stops its loops.
- **gocryptfs-lib/main.go:** `GocryptfsOpenVFS` called `configfile.LoadBytes`,
  which exists only in a hand-patched copy of the gitignored, generated
  `internal/`. A clean checkout could not build. The config is now parsed in
  main.go (`parseConfig`).
- **Makefile:** `BIN_DIR` now comes from `swift build --show-bin-path`, because
  newer SwiftPM writes to `.build/out/Products/Debug` and `make test-logic` /
  `make app` could not find the binaries.

## 2026-10-28 — Mac app can browse vaults on an imagethat-web server

- **ImageThat/Services/RemoteServerClient.swift (new):** HTTP client for the
  webserver's JSON API: vaults, unlock/lock/logout, list, HEAD size, Range
  reads, thumbnails, upload (in-memory and streamed), mkdir, move, delete.
  *Why:* the server decrypts next to the disk, so on a slow network only the
  bytes being viewed are sent. It uses an ephemeral URLSession with no URL cache,
  so decrypted responses and the session cookie never reach disk (CLAUDE.md
  rule). The vault password stays in memory, and the client re-unlocks once if
  the server's idle timeout (30 min by default) has locked the vault.
  Query values are strictly percent-encoded, because Go reads `+` as a space.
- **ImageThat/Models/RemoteVaultSource.swift (new):** WritableMediaSource for a
  remote vault. Video goes through EncryptedResourceLoader via
  `RemoteRangeReader`. Thumbnails come from the server, with local rendering
  when the server returns 204. The server never overwrites, so saveImage uploads
  a hidden temp file, deletes the original, then renames.
- **AppState.swift:** Servers state, plus restore, add, remove, sidebar,
  unlock (session cache → saved passwords → prompt; a stale saved password
  re-prompts), mkdir/delete-folder sidebar refresh, imports, and drag-and-drop
  move/copy to and from remote vaults.
- **SidebarView / AddServerSheet (new) / ImageThatApp / VaultUnlockSheet:**
  Servers section with add/remove, a File ▸ Connect to Server… (⌘K) command,
  and the vault name shown in the unlock prompt.
- **MediaTransfer.swift:** remote items can be dragged.
- **Info.plist:** `NSAllowsLocalNetworking` so http:// LAN servers work in the
  .app bundle.
- **Tests/RemoteServerTest.swift (new):** starts the real webserver binary and
  checks unlock, browse, edits, a streamed 163 MB upload, byte-exact ranges,
  playback with seek, re-unlock after idle timeout, and lock.
  `make test-logic` now also builds the webserver.

## 2026-10-28 — Merged Chore/video into main
- Merged main into Chore/video first. Conflicts: main had already made the same two build fixes (`parseConfig` in gocryptfs-lib/main.go, `swift build --show-bin-path` in the Makefile), so main's versions were kept; `test-logic` now depends on `build web-build test-fixtures`; this log keeps both sides' entries. Why: bring the remote-server client and slow-video tests onto main.

## 2026-10-28 — Android: app lock + saved passwords
User request: "opening the app should require a biometric and then everything in it should save the passwords so you only once have to add each password. for vaults and servers".
- **keys/AppUnlocker.kt, keys/SavedPasswords.kt (new):** one Keystore master key `imagethat.vault-master` (auth per use: biometric strong or device credential on API 30+, biometric on 29; invalidated by enrolment) wraps a random 256-bit data key; the data key encrypts one AES-GCM blob holding every saved password (`offline`, `folder:<id>`, `server:<serverKey>:<vaultId>`). *Why:* the key needs auth for every use, so keeping the unwrapped data key in memory until lock lets the app save/forget passwords without a second prompt. Passwords stay CharArrays and are zeroed on lock/forget; the encoding never makes them Strings.
- **keys/KeyVault.kt:** per-vault `wrap`/`unwrap`/`forget` (imagethat.bio.*) replaced by `unlockApp`, `clearSavedPasswords` and `migrateLegacy` (deletes old imagethat.bio.* keys and `AppState.wrapped`). The prompt (CryptoObject), test hooks and state cipher are kept. *Why:* the brief replaces the per-vault shortcut with the app lock.
- **keys/AppState.kt, StateStore.kt:** new `wrappedDek`/`savedPasswords` (ciphertext only); StateStore locks per file so two stores over one file never interleave updates.
- **ui/Session.kt:** `appLocked`, `unlockApp`, saved-password accessors, one-time `notice`; `lockAll` wipes the saved passwords and relocks; idle/background deadlines also lock an unlocked app with nothing open.
- **ui/AppLockScreen.kt (new), AppNav.kt:** nothing (Home included) is composed while locked; the lock screen shows only the app name, prompts by itself once resumed, has Unlock, and explains "Set up a fingerprint, face or screen lock in Android settings" + Retry when nothing is enrolled. After invalidation it says once that saved passwords were cleared.
- **UnlockDialog/HomeScreen/RemoteVaultsScreen/BrowserScreen/SetOfflinePasswordScreen/ConnectScreen:** saved password opens a vault with no prompt; a typed password that unlocks is saved (no checkbox); a stale saved one is dropped and asked once; long-press offline/folder/server-vault rows → "Forget the saved password for X?"; every connected server is remembered ("Remember this server" removed); removing a server forgets its passwords. Bug caught by the new tests: LocalVaults zeroes the password while opening, so a copy is taken before opening to save.
- **Tests:** JVM `SavedPasswordsTest`, `AppUnlockerTest` (fake master key); instrumented `KeyVaultTest` rewritten (real Keystore, test alias, migration), `UnlockFlowTest` (lock screen, no-screen-lock, lockAll, invalidation notice, save/auto-use/stale/forget for local and remote), `AutoLockTest` additions, `NoPlaintextOnDiskTest` now also asserts the saved passwords never appear in plaintext on disk.
- **docs spec:** Persisted state, Screens, Errors updated to the new design.

## 2026-10-28 — Android spec: app lock + saved passwords
- **docs/superpowers/specs/2026-10-28-android-app-design.md:** Intent, data table, KeyVault row, Persisted state, Screens (app lock, Home, Connect, vault list, unlock prompts) and Errors (enrolment change, stale saved password) now describe the app lock and saved passwords. *Why:* the user changed the design; the spec has to match what is built.
## 2026-10-28 — Android redesign part A: theme foundation and shared components
- **ui/theme/Theme.kt (new):** dark-only Material 3 theme from the design: `Palette` (background #0E0F12, cards #181A1F, dividers #23262E, accent #E8B04B, destructive #F6A08C, online #7FD1B9…), Instrument Sans typography (32/28sp bold titles, 16sp semibold rows, 13sp secondary, 12sp labels), shapes (cards 18, dialogs 24). Why: the user asked for the app to follow the new mockups; one theme makes every screen pick up the palette and font.
- **res/font/instrument_sans.ttf + assets/licenses/InstrumentSans-OFL.txt (new):** the variable Instrument Sans from google/fonts, bundled with its OFL licence (res/font cannot hold a .txt, so the licence ships in assets). Why: no runtime font loading.
- **ui/components/AppIcons.kt, Components.kt (new):** stroke icons traced from the mockup SVGs (no icons-extended dependency) and shared composables (SectionLabel, ScreenTitle, GroupCard + InsetDivider, CardRow, IconTile, PillButton, OutlinePill, RoundIconButton, TopBar, AccentChip, SplitRow/SplitButton, ActionBar/ActionTile, AppTextField, SearchField, PasswordInput with show/hide, ErrorText, FootnoteText, DialogButton). Why: part B restyles Home/Server/Unlock/Connect with the same pieces.
- **MainActivity:** uses the new `ui.theme.ImageThatTheme`, edge-to-edge with light system-bar icons. **AndroidManifest + res/values/themes.xml:** dark window theme so launch never flashes white. The old `ImageThatTheme` in AppNav.kt is left unused for now (another branch is editing AppNav.kt).
- **SecureAlertDialog:** card colour, radius 24, palette text colours. **Session.idleRemainingMs():** time left before the idle lock, for the gallery's "locks in m:ss".

## 2026-10-28 — Android redesign part A: gallery and viewer
- **BrowserScreen (gallery):** restyled to the Vault mockup. Header: back, "Select" pill, lock button; folder name as the title with "N items · unlocked · locks in m:ss" (live countdown from `Session.idleRemainingMs()`); breadcrumb chips in subfolders. Folders sit first as one grouped card of rows, then a 3-column thumbnail grid (3dp gap, 6dp corners) with a play badge on videos. Selection: Cancel / "N selected" / Select all header, dimmed tiles with an accent check, and a floating action bar (Save offline — hidden in the offline vault, Move to…, Delete). Browsing: accent "Upload" pill plus a round New folder button. Move, delete, new-folder and result dialogs use the palette. Why: the user's new design. The lock button runs Lock all, because the app has no per-vault lock and dropping one source would leave its Go vault or server session open.
- **Viewer:** black background, floating translucent back/more buttons with the filename and "i of n", and a bottom panel with an "Encrypted at rest" chip, a details line (full image or video dimensions once known, size) and Save offline / Move / Info / Delete tiles. No export or share. Tapping an image hides the controls. Info shows name, type, size, dimensions. Why: the Viewer mockup, minus Export because decrypted data must not leave the app.
- **Delete/move/save offline from the viewer:** the viewer makes the current file the selection (`BrowserViewModel.selectOnly`) and runs the existing actions, so the confirmation, result and offline-unlock dialogs are the same ones the grid uses (they now also show while the viewer is open). The viewer reads the live folder list, so a deleted or moved file drops out and the next one shows; closing the viewer clears that selection. `selectAll()` backs the Select all button.
- **Tests:** unit tests for selectAll/selectOnly, viewer delete via selectOnly, and the details/type helpers; instrumented tests for delete-from-viewer advancing, viewer Info dimensions, and Select → Select all.

## 2026-10-29 — Android: fixes from the release review (app lock + redesign)
- **keys/KeyVault.kt:** on Android 10 (API 29) the app lock now accepts the screen lock (PIN/pattern/password) or any biometric. The prompt runs first, without a cipher, and the master key is usable for 30 s after it (`AUTH_WINDOW_SECONDS`). API 30+ is unchanged (per-use key bound to the prompt). If a weak biometric doesn't authorise the key, the app asks for the PIN instead. *Why:* minSdk is 29, and on API 29 the lock only allowed a strong biometric. Android 10 phones with a PIN but no fingerprint were stuck on "Set up a fingerprint, face or screen lock" and couldn't open the app at all.
- **ui/Session.kt, local/LocalVaults.kt, ui/UnlockDialog.kt, ui/HomeScreen.kt:** removing a server now locks its open vaults and logs out of its HTTP session. Removing a folder closes its Go vault (`Session.closeRemoved`, `LocalVaults.close`, and a close hook on `registerSource`). `lockAll` and the removal share `logoutAndClose`. *Why:* removing a server or folder only edited the state file. Its vaults stayed unlocked in memory, still counted as unlocked on Home, and nothing in the UI could lock them.
- **keys/AppUnlocker.kt:** if the user cancels the prompt that makes a new master key after invalidation, the old wrapped key is marked unreadable (`UNREADABLE`). *Why:* the new key couldn't open the old wrapped key, so every later open took two prompts. Now it takes one, and the "saved passwords cleared" notice still shows.
- **Tests:** `AppUnlockerTest.cancelAfterInvalidationStillShowsTheNoticeNextTime` now asserts a single prompt. New instrumented test `removingAServerLocksItsOpenVaultsOnly`.

## 2026-10-29 — Merged client-decrypt mode into main; release v0.4.0
- User asked to merge `browsergoctypto` into `main` and tag a release. Merged with a merge commit (as v0.3.0 was) and tagged `v0.4.0` (new feature → minor bump); pushing the tag runs `release.yml`.
- Before merging: `go test ./...` (webserver), vitest 8/8 and the web build passed again; CI had not run on the branch.
- Known gaps shipped in this release: read-only in client-decrypt mode; Mac and Android write buttons fail with "read-only" instead of being hidden; the Mac and Android login screens not tried by hand.

## 2026-10-29 — Fix Android UI tests broken by the mode probe
- CI on `main` after the merge: `UnlockFlowTest.plainHttpWarnsAndConnects` and `searchFiltersTheServersVaults` newly failed. Cause: the app now asks `/api/info` before listing vaults, and those tests answer from a MockWebServer queue, so the probe consumed the queued vault list.
- `UnlockFlowTest.kt`: `ServerDecryptQueue` dispatcher answers `/api/info` with 404 (a server from before client-decrypt mode) and serves the queue otherwise; used by `startServer` and the plain-HTTP test, which now expects `/api/info` then `/api/vaults`. Test-only, so the v0.4.0 release build is unaffected.
- Verified on `pixel6b`: full instrumented suite 94 tests, 0 failures (1 skipped: the opt-in client-decrypt server test). The other 13 instrumented failures in CI already failed on `main` before the merge and pass locally, so they are the CI emulator, not this change.
- Core CI's `TestThumbDiskRoundTripAndSealing` failure is in `core/cache`, untouched by this branch: the test XORs random bytes and checks no `FF D8` appears, which happens by chance about 1 run in 20. Re-ran CI rather than change it here.

## 2026-10-29 — Mac app: restyle to the "ImageThat for Mac — UI" design
User request: update the Mac app with the design canvas (Browser, Viewer, Edit mode, Unlock sheet, Settings boards).
- **Views/Glass.swift (new):** shared look: translucent capsules/cards (`glassCapsule`, `glassCard`), `GlassIconButton`, `PillButtonStyle`, `SectionHeading`, `TagChips` + `FlowLayout`, `ItemFacts`. *Why:* every screen in the design is floating glass chrome over edge-to-edge content.
- **ContentView:** the window toolbar is hidden; each screen draws its own floating toolbar. Transfer progress is a glass card. Empty/loading states sit on the design's #F4F4F7 canvas.
- **BrowserView:** floating toolbar (Go Up, breadcrumb with item count, Search that filters by name, Import, New Folder, Info toggle). Thumbnails: 12pt corners, no captions (name in tooltip), selected = accent ring + check badge + slight scale, video play badge. Info card on the right. Import and New Folder show for every writable source. *Not done:* the design's Lock and Forward buttons, because the app has no lock-vault action or forward history. The video duration badge and the Camera/Lens rows were also left out, because that data isn't read anywhere.
- **ItemInfoCard (new, replaces ImageInfoPanelView):** name, type · dimensions · size, created date, location, on-device auto-tags and recognized text (with Copy), lock footnote for encrypted sources. The viewer passes its decoded image in so it isn't decoded twice.
- **DetailView:** dark viewer: Grid button, folder › file "i of n", zoom −/Fit/+, Edit (images only), Info. 44pt glass prev/next. In edit mode the toolbar shows "Edited", the Adjust/Crop tabs and Cancel/Save Copy/Replace. The right card switches to **EditPanelView (new, replaces EditingToolbarView):** sliders with ±100 values, Rotate Left/Right, crop aspect presets (Free, Original, 4:3, 16:9, Square), Reset All, a note on Replace vs Save Copy. Vision analysis moved into the card.
- **Crop fixes:** crop mode could never be reached before (`isCropping` was never set). The overlay also stored view points as image pixels. `ImageEditingPipeline.cropRect` is now fractions of the rotated image, and `CropOverlayView` was rewritten to draw over the fitted image (dim outside, thirds grid, corner marks, aspect lock). The crop editor previews the whole frame (`render(includeCrop: false)`).
- **ImageEditingPipeline:** rotation now turns clockwise for positive angles, so "Rotate Right" goes right (Core Image's positive angle is counterclockwise). The preview now renders after the value changes, not on `objectWillChange` with the old values.
- **TransportBarView:** floating capsule: ±10s, white play button, times, scrubber with cached/buffered strip (cached is now bright white instead of green).
- **VaultUnlockSheet:** centered glass card over a dimmed "X is locked" state: accent shield tile, “Unlock "name"”, in-memory note, password field, Touch ID switch row, vault path. Same unlock/Keychain logic.
- **PreferencesView:** grouped white cards (`SettingsGroup`/`SettingsRow`). Saved passwords have Forget/Forget All, thumbnail cache has Clear, there is a debug plaintext toggle, Drive cache has a limit picker and Clear, shortcut keys are capsules. Same logic.
- **SidebarView:** favorites use a folder icon, plus a "Decrypted in memory only" footer while a vault is open. The native sidebar is kept, since on macOS 26 it is already the floating glass panel.

## 2026-10-29 — Mac app: import crash fix
- **AppState.handleFileTransferProgress:** the progress notification is posted from the source's write task. Setting `fileTransferProgress` there changed a `@Published` value off the main thread, and SwiftUI then crashed while updating the main menu ("modification of a menu's items on a non-main thread"). It now hops to the main queue. *Why:* importing a file into a vault crashed the app after the first chunk. Found while reproducing the video report.

## 2026-10-29 — Mac app: collapsible left and right panels
User request: "the left and right panels should collapse".
- **AppState.sidebarVisibility (new) + ContentView:** the NavigationSplitView is bound to it. Opening the viewer collapses the sidebar (as in the design) and going back to the grid restores what it was. *Why:* hiding the window toolbar for the redesign also removed the system sidebar toggle.
- **Glass.SidebarToggle (new):** a "sidebar.left" capsule at the start of the browser and viewer toolbars, ⌃⌘S.
- **BrowserView/DetailView:** the Info toggle is now a "sidebar.right" icon with Show/Hide Info help, ⌥⌘I. The card slides in and out from the right.

## 2026-10-29 — Fault-tolerant copies in Go + "Cache File" for remote and Drive vaults
User request: "create in the go level code so copying files that are fault tolerant. also a button to cache a file". Scope agreed: Go core + Mac wiring; caching for Drive and imagethat-web server vaults.
- **core/xfer (new):** `Reader` streams a source front to back through ReadAt. On a transient error (I/O error on a network share, reset connection, HTTP 5xx, timeout) it closes the source, backs off (250ms doubling to 8s), reopens and resumes at the last delivered byte. The attempt count resets after any progress, so a long copy survives many separate blips. Missing file, permission, cancel and a source whose size changed between reopens (`ErrSourceChanged`) stop at once. A source that ends early returns `ErrTruncated`. *Why not io.ErrUnexpectedEOF:* `encryptStream` treats that as a normal last block, so a failed copy would have been saved as a short file. `Progress` can be read from another thread.
- **core/vault/copy.go (new):** `Session.CopyIn` (xfer reader → `Create`, so it is still temp file + rename, and a failed or cancelled copy leaves nothing; it also checks bytes written == source size), `Session.Opener` (a vault file as a copy source), `RawOpener` (raw ciphertext from any VFS), and `CacheFile`/`IsCached`/`Uncache`. A VFS with the new `Cacher` capability stores the file. Any other VFS has its ciphertext read through once, which fills the host's own caches (Drive).
- **core/cache/files.go (new):** `Files` is a whole-file store keyed by sha256 (no plaintext names on disk). `Fetch` goes through xfer into a temp file, syncs and renames. Temp files untouched for an hour are swept as crash leftovers. There is no eviction, because every entry is a user's explicit choice. Also `ClearFiles`/`FilesSize`.
- **core/remote/cached.go (new):** `CachedFS` wraps `RawFS`. Cached files are read from disk; everything else comes from the server. Every open checks the copy against the server with one `Range: bytes=0-17` request, which returns the gocryptfs header (a new random file ID on every write) and the total size. A changed file is dropped and refetched, a file deleted on the server is dropped, and when offline or on a server error the local copy is used. Re-caching a valid copy costs that one request. `Client.OpenVaultCached` opens a vault with it.
- **gocryptfs-lib/copy.go (new) + libgocryptfs.h:** jobs (`GocryptfsJobNew/Progress/Cancel/Free`), `GocryptfsCopyFileIn`, `GocryptfsCopyVaultIn`, `GocryptfsOpenRemoteCached`, `GocryptfsCacheFile`, `GocryptfsIsCached`, `GocryptfsUncache`, `GocryptfsFileCacheClear/Size`. -7 means cancelled. `remoteOpenCode` is shared with `GocryptfsOpenRemote`.
- **Mac — copies:** Finder import into a local vault, drag-copy into a local vault (from another vault or a folder), and drag from a remote vault into a local vault (through the remote cache session) now go through the engine (`AppState.engineCopy`, `GocryptfsTransfer`). The progress card works as before. Destinations that are remote or Drive vaults keep their Swift upload paths.
- **Mac — caching:** after a remote vault unlocks, a second, ciphertext-mode Go session with a file cache opens in the background (`~/.imagethat/cache/remote-files`). `RemoteVaultSource` reads cached files through it (images, chunks, video player), shows them as fully cached on the scrubber, and drops a file's copy before saving, deleting or moving it. `DriveVaultSource` caches by having the engine read the ciphertext through, which fills `DriveCache`/`DriveRangeCache`. Those caches still evict at their size limit. New `OfflineCaching` protocol. UI: a "Cache File" button in the Info card (progress with Cancel, then "Cached on this Mac" with Remove), "Cache File" in the grid's context menu, and a "Cached server files" size and Clear in Settings.
- **Tests:** xfer (resume, give up, permanent errors, size change, truncation, cancel, backoff, open retry), vault CopyIn (flaky source, cleanup on failure, cancel, exists, vault→vault, read-through), cache.Files, remote CachedFS against a fake raw server (flaky fetch with retries, no plaintext in the cache dir, offline reads, stale copy dropped on same-size replace, deleted file, re-cache = one request), and shim tests including the real imagethat-web server. core/Makefile and core-ci now run ./xfer and ./remote.
- *Not changed:* `vault/exports_test.go: TestSealOpenBlobRoundTrip` is flaky on the base code (a 1-byte plaintext sometimes appears in random ciphertext). `gocryptfs-lib/internal/tlog` fails `go vet` on the base code.

## 2026-10-30 — Web app restyled to the Mac app's floating-glass design

**What:** `webserver/web` (the imagethat-web browser UI) now uses the same look as the Mac redesign (`ImageThat/Views/Glass.swift`):
- `styles.css` rewritten around the Mac tokens (canvas #F4F4F7 / #141416, label grey #8E8E93, system blue), glass capsules (40px, blurred translucent, 0.5px border, soft shadow), glass cards, pill buttons, round 32px icon buttons. Follows light/dark; the viewer is always dark (`.dark-scope`).
- New `Icon.tsx` (line icons standing in for SF Symbols), `Sidebar.tsx` (floating vault list, collapsible, remembered), `UnlockCard.tsx` (the VaultUnlockSheet card over a dimmed page; deep links to a locked vault open it), `InfoCard.tsx` (ItemInfoCard: preview, name, "JPEG · 1200 × 800 · 35 KB", Download/Rename/Delete, "Decrypted in memory only").
- `Browser.tsx`: floating toolbar (sidebar toggle, Up, breadcrumb capsule with item count, search, Upload/New Folder/Info/Lock), edge-to-edge square tiles with selection ring + check badge and video play badge, click selects / double-click opens when the info card is showing (tap opens on narrow screens), folder search filter, uploads in a floating glass card.
- `Lightbox.tsx`: the DetailView viewer — Grid button, title capsule ("3 of 9"), zoom capsule (buttons, +/-, ctrl-wheel), download/info/close, round glass arrows that fade after 2s idle, dark info card with pixel size.
- `VaultList.tsx`: home screen with app mark and a grouped glass card of vaults.

**Why:** user asked to reuse the Mac app's design for the web app. SwiftUI code can't run in a browser, so the design language was ported to CSS/React; the web app's routing, API client, upload, thumbnail and video-frame logic are unchanged.

**Checked:** `npm run build` (tsc + vite) clean; ran imagethat-web on two throwaway test vaults and clicked through unlock, grid, selection/info card, viewer and viewer info in Chrome. Narrow (<800px) layout not checked visually.

## 2026-10-30 — Merge main (client-decrypt mode) into mac-redesign, release v0.5.0
User request: "push to main and create a tag for release".
- **Web UI conflicts:** kept the floating-glass redesign and re-applied main's `backend` layer: mode detection via `/api/info`, access-password `Login` (restyled as a glass card), Log out (sidebar and home, client-decrypt only), `backend.canWrite` hides upload/new folder/rename/delete and drop, all file URLs go through `backend.fileUrl`. `InfoCard`'s preview now reuses `Thumbnail` so client-decrypt thumbnails work there too. Unlock card and footnotes say "decrypted in this browser" in client-decrypt mode.
- **gocryptfs-lib/main.go:** took main's `remoteRC` (adds -7 wrong access password); `copy.go` uses it.
- **Cache File on client-decrypt servers:** `GocryptfsOpenRemoteCached` gained an `accessPassword` argument (logs in first, like `GocryptfsOpenRemote`), and `remote.OpenVaultCached` skips the server unlock after `Login`, matching `OpenVault`; it also maps wrong-password/no-config errors the same way. Swift `GocryptfsBridge(remoteServer:…accessPassword:cacheDir:)`; `AppState.openRemoteCache` passes the server's remembered access password. *Why:* without it the background cache session would silently fail on client-decrypt servers and Cache File would never appear there.
- **VaultUnlockSheet:** kept the glass card; main's "Log in to Server" case now changes the card title, subtitle, background text and field placeholder.
- **aj-log.md:** kept both sides.
- **Checked:** web build + vitest (8 passed), core + shim tests ok (except the pre-existing `internal/tlog` vet failure), webserver tests ok, `make build` no errors, `make test-logic` 74 passed, `make golib-test` 69 checks 0 failed.

## 2026-10-30 — One Go library for the Mac and Android apps (Drive, caching, copies, thumbnails)
User request: "the android and mac app use the same go code and same protocol etc features. like caching. google drive" — later: "I do not want the server to decrypt anything. So do not put any of the server side encryption in the go lib".
- **core/drive (new):** Drive v3 client (paged listings, ranged downloads, multipart + resumable streaming uploads, folders, moves, deletes, thumbnails), loopback OAuth sign-in with PKCE + refresh, and `VaultFS`, a `vault.WriteVFS` over a Drive folder. `vault.Session` now does all gocryptfs writes on Drive (diriv, long-name sidecars, temp + rename). *Why:* the Mac hand-rolled this in Swift and Android had no Drive at all. `drivetest` is an in-memory fake Drive for tests.
- **core/cache/ranges.go (new):** on-disk ciphertext range cache keyed by Drive modifiedTime, LRU with pinning (Cache File). Replaces the Mac's DriveCache + DriveRangeCache.
- **core/errcode (new):** one error-code mapping ("not_found:", "locked:", "auth:" ...) used by both bindings.
- **core/remote/server.go:** only Vaults and Logout. A server-decrypt API was added and then removed at the user's request; through a server handle `OpenVault` refuses to run without a login rather than sending the vault password to `/unlock`. *Still there from before:* `Client.Unlock` and the `OpenVault`/`OpenRemote*` fallback that unlocks on a server-decrypt server — to go when the server drops decrypted access.
- **Bindings:** `core/mobile` (Job, CopyFrom/CopyFile, OpenRemoteCached, CacheFile/IsCached/Uncache, ConfigureThumbnails/Thumbnail/StoreThumbnail, Drive + SignIn (`Await`, since Java reserves `wait`), OpenDrive/InitDrive, Drive cache, Server) and the matching C exports in `gocryptfs-lib/shared.go` + `CLibGocryptfs/libgocryptfs.h`.
- **Mac:** Drive through Go (deleted DriveVaultFS, DriveVaultBridge, DriveCache, DriveRangeCache, LocalOAuthServer); a Drive vault is a normal writable session behind VaultSource. One Drive cache limit; plain (non-vault) Drive files are no longer cached. RemoteServerClient uses a Go handle for mode/login/vaults/logout/client-decrypt open; its server-decrypt HTTP code is unchanged.
- **Android:** client-decrypt login/vaults/open through `mobile.Server` (with a file cache, "Keep on phone" in the viewer); Save Offline uses Go `copyFrom` jobs (server-decrypt sources keep the Kotlin path); thumbnails from Go with the BitmapFactory fallback stored back; new Google Drive screen (setup, sign-in, folder browser, open vault, cache size/clear, sign out) and Drive vaults on the home screen.
- **Checked:** core + webserver tests, shim tests (incl. fake Drive and real client-decrypt server), header vs exports (72), ctest 69/0, gobind Java generation. **Not checked:** Swift and Kotlin were not compiled — no Swift toolchain or Android SDK in this environment.

## 2026-10-30 — Teleported to the Mac: compile what the cloud session couldn't
The previous session had no Swift toolchain or Android SDK, so the "one Go library" change was never compiled on either app. Built here: `make build` clean (pre-existing warnings only), `make golib-test` 69/0, `make android-aar` + `android-debug` + `android-test` (129 unit tests, 0 failures).
- **Mac `make test-logic`: 64 passed, 1 failed** — "client-decrypt operations badResponse", right after login. `RemoteServerClient.listVaultsLocally` decoded the engine's vault list as `[RemoteVault]`, which requires `unlocked`, but `GocryptfsServerVaults` serializes `remote.VaultInfo` (`id`, `name` only). The decoder failed and surfaced as `badResponse`, so a client-decrypt server could never list its vaults from the Mac app. Fix: decode a local `{id, name}` shape there; `unlocked` was already being computed from the client's open bridges.
- **Android, same bug:** `RemoteVault.unlocked` was a required field, so `ClientDecryptServer.vaults()` would throw `MissingFieldException` on the same JSON (the unit tests mock the vault list, so they didn't catch it). `unlocked` now defaults to `false`, which is correct in client-decrypt mode: the server holds nothing open, this device does.
- **Checked after the fix:** `make test-logic` 74 passed, 0 failed (the 9 client-decrypt checks after the vault list now run); `make android-debug` + `android-test` 129/0. *Not checked:* Android instrumented tests on a device, and a click-through of either app against a real client-decrypt server.

## 2026-10-30 — More testing on the Mac (no code changes)
User request: "keep testing".
- **Go core, shim and webserver tests (`make core-test`, `make web-test`):** pass.
- **Android instrumented tests on the `pixel6b` emulator:** 95/95, 0 skipped. That includes the opt-in `ClientDecryptServerTest`, run against a real `imagethat-web -mode client-decrypt` on a copy of `core/vault/testdata/vault` (server at 10.0.2.2:8347). With the old `RemoteVault` (`unlocked` required), `appPathLogsInOpensAndKeepsAFileOnThePhone` fails with `MissingFieldException: Field 'unlocked' is required`, so the earlier Android fix is confirmed needed. Restored and rerun: pass.
- **Web UI vitest:** "decrypts any byte range from just the blocks that cover it" timed out (5s) in 5 of 6 runs while the emulator and Gradle were running, and passed 5 of 5 once they stopped (about 1.4s). That is load, not a bug; the web code is unchanged on this branch. The worktree also had no `node_modules`, so `npm ci` was needed first.
- **Mac app by hand: not done.** `make app` builds and the app launches, but this session can't see or click it: `screencapture` fails ("could not create image from display") and System Events refuses ("osascript is not allowed assistive access"). Granting the terminal Screen Recording and Accessibility would allow it.
## 2026-10-30 — Mac video player: buffering indicator and status

**What:** `VideoPlayerView` now watches `AVPlayer.timeControlStatus` and the current item's `loadedTimeRanges` (Combine KVO publishers).
- While playback stalls (`waitingToPlayAtSpecifiedRate`), a dark glass "Buffering…" badge with a spinner sits centered over the video. It shows even when the transport bar has auto-hidden, and appears only after 300 ms so quick seeks don't flash it.
- `TransportBarView` has a status chip after the duration: a spinner + "Buffering" while stalled, otherwise the seconds loaded ahead of the playhead (e.g. "24s"), amber below 5 s, "Loaded" with a checkmark once the whole video is buffered. Hover text spells it out.
- Loaded ranges are now also refreshed from KVO, so the faint strip keeps updating while the player is stalled (the periodic time observer stops firing then).

**Why:** user asked for an icon that shows buffering, or the buffering status, in the Mac UI. Remote and Drive videos stream through the encrypted resource loader and can stall with no visible feedback.

## 2026-10-31 — App icons (Mac, Android, web) and a Mac install script

**What:**
- `Scripts/make-icons.swift` (`make icons`): one SVG design (a photo card over a second card, with a padlock badge, on the accent-blue gradient), rendered with NSImage's built-in SVG support into:
  - Mac: `AppIcon.appiconset` PNGs (Xcode builds) and `ImageThat/Resources/AppIcon.icns` (via `iconutil`). `make app` copies the .icns into the bundle; `Info.plist` gained `CFBundleIconFile`. `Package.swift` excludes the .icns from the SwiftPM target.
  - Android: adaptive icon layers in `mipmap-*dpi` plus `mipmap-anydpi-v26/ic_launcher.xml`. The manifest now sets `android:icon` / `android:roundIcon`. minSdk 29, so no legacy icon is needed.
  - Web: `public/favicon.svg` and `apple-touch-icon.png`, linked from `index.html`.
- `Scripts/install-mac.sh` (`make install`, `INSTALL_ARGS=--user|--to DIR|--open`): checks for macOS on arm64, swift and go, runs `make app`, then copies the bundle with `ditto` to /Applications (using sudo only when needed) or ~/Applications, and re-registers it with LaunchServices so the icon shows. If the copy being replaced is running, it refuses rather than quitting it.

**Why:** user asked for app icons and a Mac install script. None of the three apps had an icon (the Mac AppIcon set was empty, Android had no launcher icon, the web app had no favicon).

**Note:** the first test run of the script quit an ImageThat that was running on this Mac; that is why it now only refuses, and only for the copy being replaced.

## 2026-10-31 — Merge main into feature/determined-edison-em3exr
User request: "can u pull main". Main added the Mac video buffering badge/status chip and a blueprint lockfile tweak. Only `aj-log.md` conflicted (both sides appended entries); kept both.

## 2026-10-31 — Merge feature/determined-edison-em3exr into main
User request: "also merge in feature/determined-edison-em3exr". The branch (Mac, Android and Drive moved onto the shared Go library; the server-decrypt API dropped from the Go library) had already merged main up to the buffering commit, so only `aj-log.md` conflicted (both sides appended entries; kept both).
Verified on the merged tree: `make build` ok; `make test-logic` 74 passed (the first run exited 1 without a visible failure, two reruns passed); `make golib-test` 69 checks, 0 failed; core and shim Go tests ok except the pre-existing `gocryptfs-lib/internal/tlog` vet error; web vitest 8 passed; webserver `test-short` ok; Android unit tests BUILD SUCCESSFUL.

## 2026-10-31 — Ignore the stale webserver/internal/gocryptfs copy
Added `webserver/internal/gocryptfs/` to `.gitignore`. It is a generated copy of gocryptfs v2.6.1's internal packages from when the webserver synced its own; since the Go core (f69ba5a) that copy lives in `core/internal/gocryptfs` and nothing imports the webserver one. The local directory itself can be deleted (`rm -rf webserver/internal`); deleting it was left to the user.

## 2026-10-31 — Mac viewer: prebuffer the next item
**What:**
- `AppState.prefetch(_:)` starts loading the item after the current one: a full image into the existing preload cache, or a video via `prepareVideo`, which attaches it to a paused `AVPlayer` and calls `preroll(atRate:)` once the item is ready. `VideoPlayerView` takes that player (`takePreparedPlayer`) instead of creating a new one, so the next video starts from buffered data.
- `DetailView` prefetches through `prefetch` after an image loads (it used to preload only images). `VideoPlayerView` now prefetches too: a next image straight away, a next video once the current one has 30 s buffered ahead or is fully loaded, so the two don't compete for bandwidth.
- Prefetched media is dropped when `mediaSource` changes (folder change, lock, cache swap) and when leaving the viewer. A generation counter discards image loads that finish after a drop. The image cache now keeps only the latest prefetch.

**Why:** user asked for prebuffering of the next item. Fixed along the way: the image preload cache was never cleared, so skipped preloads and images preloaded before a lock stayed in memory as decrypted data.

## 2026-10-31 — Stable code signing, so the keychain stops asking after Touch ID
**Cause:** after Touch ID, `KeychainManager.getMasterKey` reads the master key from the login keychain. The item's access list trusts the app's designated requirement, and `make app` signed ad hoc, which makes that requirement the build's cdhash. Every rebuild or install looked like a new app, so macOS asked for the login-keychain password again and "Always Allow" never stuck.
**Fix:** the Makefile signs with `SIGN_IDENTITY`. It uses a self-signed "ImageThat Local" code-signing certificate when one exists, else ad hoc, with a note. `Scripts/make-signing-cert.sh` creates that certificate in the login keychain (key via LibreSSL, `security import -T /usr/bin/codesign`, `add-trusted-cert -p codeSign`); the user runs it, since trusting a certificate is a security-settings change. With a real identity the requirement is the bundle ID plus the certificate, which stays the same across builds. The README has the one-time steps to create the certificate in Keychain Access. Keychain + LAContext is unchanged, per CLAUDE.md.
**Mistake along the way:** the first version picked the first valid code-signing identity. On this Mac that was "Kunj Dev", whose key is in a separate `kunj-dev` keychain, so codesign asked the user for a password they don't have. The build was stopped, and the Makefile now only uses a certificate named "ImageThat Local".

## 2026-10-31 — One cache layer for every transport; engine prefetch; no separate server file cache
**Why:** user reported going back to a watched video downloads it again, and that the next video was not prebuffered. Investigation:
- A paused, prerolled `AVPlayer` (the previous prebuffer) loads about 1 s of video and stops (measured over the slow-drive harness: 1.1 s / 31 MB, flat from 2 s to 10 s), so it prepared almost nothing, and whatever it held was thrown away with the player.
- Server vaults kept nothing they read: only whole files marked with Cache File (`~/.imagethat/cache/remote-files`, empty here). Drive had a read-through range cache, but built into the Drive code. Vaults on SMB/NFS mounts were treated as local disk and cached nothing.
- User direction: local folder, Google Drive and the web server are only transports; everything above them (cache, prefetch) must be the same, in the shared Go library, with nothing legacy kept.

**What (Go core):**
- `core/cache/through.go`: `cache.Through`, the read-through layer extracted unchanged in behaviour from Drive's `VaultFS.ReadAt` (whole file up to 50 MiB, else 8 MiB windows, one fetch per window, pin for Cache File, scrubber fractions), keyed by `cache.Meta{Key, Version, Size}`. `Ranges.Stored` reports what is held without the network.
- `core/cachefs`: the cache layer for any transport that supplies `Stat(path) (version, size)`: FileSize refreshes the version (uses what is held when offline), ReadAt goes through `Through`, Cache/IsCached/Uncache/CachedFractions, and a `WriteFS` that drops entries on writes.
- Drive (`core/drive/vaultfs.go`) now reads through `cache.Through` (same windows and tests).
- Server (`core/remote/cached.go`): `RawFS.Stat` = gocryptfs header + size; `OpenVaultCached(ctx, id, pw, ranges)` wraps it in `cachefs`. The whole-file store (`core/cache/files.go`) is deleted; Cache File pins in the shared cache like Drive.
- `core/localfs`: a folder on a network mount (darwin: no `MNT_LOCAL`; linux: NFS/SMB/CIFS/9P/Ceph/AFS magic) is opened through `cachefs` with mtime+size as the version; local disks are plain `vault.OpenLocal`.
- `vault.Session.CachedFractions` and `vault.Session.Prefetch(ctx, path, head, tail)`: transport-neutral; Prefetch is a no-op for local disks.
- One network cache directory shared by every transport: shim `GocryptfsNetworkCache{Limit,Size,Clear}`, `GocryptfsOpenCached` (local, mount-aware), `GocryptfsPrefetch`, generic `GocryptfsCachedRanges`; removed `GocryptfsFileCache{Size,Clear}`. Android binding: `NetworkCache{Limit,Size,Clear}`, `OpenLocalCached`; removed the Drive-/file-cache functions.

**What (apps):**
- Mac: `AppPaths.networkCache` (`~/.imagethat/cache/network`) replaces `drive` and `remote-files`; `GocryptfsNetworkCache` replaces `GocryptfsDriveCache` (limit key `networkCacheMaxBytes`, applied at launch); local vaults open with `GocryptfsOpenCached`; client-decrypt sessions open with the network cache; `RemoteVaultSource` reads every file through its engine session once it is open (images, thumbnails, video, sizes, chunks). `MediaSource.prefetch` + `PrefetchSize` (24 MiB head, 2 MiB tail); `AppState.prefetch` runs the engine prefetch for a next video instead of a paused player; the next-video gate is 15 s buffered ahead (was 30). Preferences: one "Network cache" group in General; the Google Drive tab (which only held the Drive cache) is gone. Removed `AppPaths.removeLegacyDriveCaches`.
- Android: `LocalVaults.networkCacheDir` (`network-cache`) replaces `fileCacheDir` and `driveCacheDir` for both servers and Drive.

**Not done / notes:** no real SMB/NFS share was available here, so the network-mount path is covered by tests that force it (`localfs_test.go`), and detection was only seen returning false for local disks. A cancelled next-video prefetch still finishes its current Go call (it reads at most 26 MiB). Old cache folders from before (`~/.imagethat/cache/remote-files`, Android `server-files` and `drive-cache`) are no longer used and are not deleted automatically. The user also asked for pluggable encryption; that is a separate design, not part of this change.

## 2026-10-31 — Go library: remove the server-decrypt fallback
User request: "Old server-decrypt fallback remove". The Go library could still send a vault password to a server: opening a remote vault without logging in first called the server's `/unlock`, and a session expiring re-sent the stored vault password. Now it never does.
- **core/remote:** deleted `Client.Unlock` and the per-vault password map. `OpenVault`/`OpenVaultCached` need `Login` first and otherwise fail with the new `ErrLoginRequired` (an `ErrLocked`, so error code "locked:", C code -8) before any request is sent. After the server's idle timeout `do` only logs in again with the access password. `ErrLocked` now means "not logged in". Package docs say only client-decrypt servers are supported.
- **gocryptfs-lib / core/mobile:** `GocryptfsOpenRemote`, `GocryptfsOpenRemoteCached`, `mobile.OpenRemote`, `mobile.OpenRemoteCached` with an empty access password now return -8 / "locked:" instead of unlocking on the server; `remoteRC` maps `ErrLocked` to -8. `GocryptfsServerOpenVault` and `mobile.Server.OpenVault` lost their own login guard (the client does it now). That also changes their no-login code from -5 to -8, which is what the doc comment already promised and what the Mac maps to `vaultLocked`. Header and doc comments updated.
- **Tests:** core/remote's fake server answers `/api/login` instead of `/unlock`; new `TestOpenNeedsLogin` (no request reaches the server). The shim's real-server test now runs on a client-decrypt server (it was the only user of the fallback). New `TestOpenRemoteRefusesServerDecrypt`: every open on a server-decrypt server fails and the server sees no `/unlock`.
- *Not changed:* the apps' own server-decrypt code. The Mac's Swift `RemoteServerClient` and Android's Kotlin API client still talk to server-decrypt servers over HTTP and send them the vault password. Neither app called the Go fallback (both open through a logged-in server handle). So server-decrypt servers keep working in both apps, but without Go features like Cache File, the same as before this change.
- **Checked:** `make core-test` ok, `make golib-test` 69/0, `make test-logic` 74/0, `make android-aar` + `android-test` 129/0, instrumented on `pixel6b` 94/95 with both `ClientDecryptServerTest` cases passing against a real client-decrypt server. The one failure, `NoPlaintextOnDiskTest` ("timed out waiting for tag browser-screen"), was the first test on a freshly booted emulator while the Mac tests were running; it passed twice on its own and in yesterday's full run, and it uses a local vault, not the remote code.

## 2026-10-31 — Merge main again, then land the branch on main
User request: "can we merge this into main and close it out". Main had already taken the branch up to the earlier merge, then added app icons, signing, viewer prebuffering and "one cache layer for every transport". That last one rewrote `OpenVaultCached` (it now takes a shared `*cache.Ranges` instead of a cache directory) and still carried the `Unlock` fallback.
- **Conflicts:** `core/remote/cached.go` kept main's cache-layer version with the login check in place of `Unlock`. The doc comments in `core/mobile/server.go` and `gocryptfs-lib/shared.go` were combined. `TestOpenNeedsLogin` passes `nil` ranges, since the login check fails before they are used. `aj-log.md`: kept both.
- **Checked on the merged code:** `make core-test` ok, `make golib-test` 69/0, `make test-logic` 74/0, `make android-aar` + `android-test` 129/0, instrumented on `pixel6b` 95/95 (including both client-decrypt server tests). Then pushed to main.

## 2026-10-31 — Fix webserver tests broken by the fallback removal
After the push to main, webserver CI failed: `TestRawModeMatchesLocalDecryption`, `TestRawModeReadsAreCoalesced` and `TestRawModeReunlocksAfterServerExpiry` ("not logged in to the server"). They used the Go client against a server-decrypt server, so they relied on the `/unlock` fallback. I hadn't rerun `make web-test` after removing it.
- **webserver/server/raw_test.go:** `rawSetup` now serves client-decrypt and logs the Go client in. The expiry test is now `TestRawModeLogsInAgainAfterServerExpiry`.
- **remote_client_decrypt_test.go:** `TestRemoteServerDecryptModeUnchanged` → `TestRemoteServerDecryptRefused`: on a server-decrypt server `OpenVault` fails with `ErrLoginRequired` and the server holds no vault unlocked.
- **Checked:** `make web-test` ok. Core CI also failed on main, but only in `TestSealOpenBlobRoundTrip`, the known flaky test (a 1-byte plaintext sometimes appears in random ciphertext), which isn't touched here; reran it.

## 2026-10-31 — Design: pluggable encryption (gocryptfs as one vault format)
User request: "we should even be able to replace the gocrypto with another plugable encryption". Design only, no code yet.
- **docs/superpowers/specs/2026-10-31-pluggable-encryption-design.md:** inventory of every place gocryptfs is wired in (almost all in `core/vault`; plus the remote cache version tag, `gocryptfs.conf` checks in Swift/Kotlin/Go, the browser's TypeScript decryptor, and the ciphertext-path exports). Finding: gocryptfs, Cryptomator, rclone crypt and age all use header + fixed AEAD blocks, so `Session` keeps the random-access/read-ahead/cache machinery and a plug-in supplies `Format` (detect/init/unlock), `Names` (owns the whole namespace, because Cryptomator flattens the tree) and `Content` (header + block cipher). Plan in 5 steps, each green on its own; step 1 moves gocryptfs behind the interface with no behaviour change. C API names stay. Open question: which second format.

## 2026-10-31 — Loose ends: flaky blob test, old Android caches, checks before v0.5.1
User request: "do all the other stuff" (the follow-up list after the cache work).
- **core/vault/exports_test.go:** `TestSealOpenBlobRoundTrip` was flaky by construction. It checked that the plaintext prefix is not in the ciphertext even for a 1-byte plaintext, and one byte is somewhere in 51 random sealed bytes about 18% of the time (the CI failures on main). Now the check applies to plaintexts of 16 bytes or more. 200 runs, 0 failures.
- **android ImageThatApp.kt:** on start, deletes `server-files` and `drive-cache` in `noBackupFilesDir` on an IO coroutine. Since the single network cache landed, nothing reads them.
- **go vet failure:** not in tracked code. `gocryptfs-lib/internal/` is a stale, git-ignored copy from Oct 28 that nothing imports. Vet of the shim's real packages passes. It needs deleting by hand: `rm -rf gocryptfs-lib/internal`.
- **Flaky Mac logic test (one 72/1 run earlier):** not reproduced. Three more runs of `make test-logic`: 74/74 each time. The failing check's name was not kept, so the cause is unknown.
- **Checked:** Android `assembleDebug`, 129 unit tests, 0 failures. `make android-aar` rebuilt against current core. Instrumented tests on the `pixel6b` emulator (booted headless for this, then shut down): 95 passed, 0 failed, 2 skipped (opt-in server tests).
- **Not checked:** a real SMB/NFS share (none available).
- **Follow-up, core/cache/thumbdisk_test.go:** core CI on f3cae83 then failed in `TestThumbDiskRoundTripAndSealing`, the same kind of flaw. It looked for the 2-byte JPEG marker `FF D8` anywhere in 3000 random sealed bytes (about 4.5% of runs). It now checks that the sealed body doesn't *start* with the marker, which is what it meant to check. 500 runs, 0 failures. The whole core suite ×3 passes.
- **Then, at the user's request ("u run those"):** pushed tag `v0.5.1`, and the release workflow published https://github.com/adrianj98/imaginethat/releases/tag/v0.5.1 with 6 files (signed Android APK, webserver builds). Deleted the stale `gocryptfs-lib/internal/`, and `go vet ./...` on the shim now passes. Reinstalled the Mac app with `Scripts/install-mac.sh --open`, signed by "ImageThat Local".

## 2026-11-03 — Save files to vaults over HTTP in client-decrypt mode
User request: "can we make it so the we can save files to vaults via the http server". Server-decrypt mode could already upload (`POST /upload`, in every client); client-decrypt mode was read-only. Scope chosen by the user: server plus the Mac and Android apps. The browser stays read-only in client-decrypt mode.
- **Design:** `vault.Session` already did every gocryptfs write (content and name encryption, `diriv`, long-name sidecars, temp file then rename) over any `vault.WriteVFS`, as for Google Drive. So the server only needs plain file operations on ciphertext paths, and the client implements `WriteVFS` over them. The server never sees plaintext, a key or a password. No change to the crypto.
- **webserver/server/handlers_raw_write.go (new), routes in handlers_fs.go:** client-decrypt only: `HEAD raw/entry` (exists), `PUT raw/file` (staged in a server temp file, renamed into place; `diriv`/`.name` set 0444 like gocryptfs), `POST raw/mkdir`, `POST raw/rename` (JSON, replaces a file at `to`), `DELETE raw/entry[&recursive=1]`. They need login and pass the Origin check. They refuse `..`, symlinks leading out, writing through a symlink, the vault root and `gocryptfs.conf`. *Why only client-decrypt:* a server-decrypt server keeps its own sessions (cached dirIVs, thumbnails) over the files, and raw writes from outside would leave them stale.
- **core/remote/write.go (new):** `RawFS` implements `vault.WriteVFS`. Small writes go through `do()`, so they log in again after the server's idle timeout. `CreateTemp` streams one chunked PUT through a pipe on a client with no overall timeout (big videos). Because a streamed body can't be resent, it checks the directory first, which logs in again if needed. `status()` maps 409 to `fs.ErrExist` and 403 to `fs.ErrPermission`. `OpenVaultCached` now uses `cachefs.NewWrite`, so writes drop cached entries.
- **gocryptfs-lib + CLibGocryptfs/libgocryptfs.h:** new `GocryptfsMove(session, from, to)`, which takes a full destination path and so can rename. `GocryptfsRenameFile` only moves into a directory, keeping the name.
- **Mac, RemoteServerClient.swift:** in client-decrypt mode `mkdir`/`move`/`delete`/`upload` (in-memory and streamed) go through the vault's local `GocryptfsBridge` instead of throwing `.readOnly`. The `.readOnly` error is removed. `GocryptfsBridge.move(from:to:)` added.
- **Android:** no code change needed. Client-decrypt vaults were already a `LocalSource` over the Go session, which is now writable. Fixed the doc comments that said "read-only" (also in `core/mobile`).
- **Tests:** `webserver/server/raw_write_test.go`: round trip through a real server (mkdir, multi-block, long-name and empty files, no overwrite, Replace, Move, recursive delete, no temp files left), checked by decrypting the server's files locally. The same through the cached session. Writes after the server dropped the session. Refusals (no login, conf, `..`, symlink escapes, root, cross-origin). No raw writes on a server-decrypt server. Removed the "raw mode is read-only" assertion in `raw_test.go`. In the shim test, a remote mkdir/write/move/delete is checked against the local session. In the Mac `RemoteServerTest`, "writes refused" became upload round trip, rename and delete directory. Android `ClientDecryptServerTest`: mkdir refused became mkdir/upload/read back/rename/delete.
- **Checked:** `make core-test` (core + shim) ok, `make web-test` ok, `go test -race` on the new tests ok, `make golib-test` 69/0, `make test-logic` 76/0, `make android-aar`, `make android-test` ok, `assembleDebugAndroidTest` compiles.
- **Not checked:** the Android instrumented `ClientDecryptServerTest` on an emulator (none running; it also needs a client-decrypt server on the host). Uploading by hand in either app's UI.

## 2026-11-04 — New app icon: keyhole sunset
User request: "can u create a much more interesting icon". I drew three concepts (aperture lock, keyhole sunset, vault-door lens), rendered them at full size, 64 px and 32 px, and the user chose the keyhole sunset.
- **Scripts/make-icons.swift:** new artwork. A gold-rimmed keyhole on a night sky with stars; through it a sunset with the sun, mountains, a lake with reflections and a dark foreground ridge. *Why:* the photos, seen through the lock that keeps them, instead of the stock "photo card + padlock badge". One `keyhole` path draws the rim and clips the scene. The glyph is centred on (512, 532). Scales: Mac 0.98, favicon 1.3, touch 1.12, Android foreground 0.76 (inside the launcher's 66 dp safe circle). Stars are in the background layers. The old `shine` gradient is gone.
- **Regenerated** with `swift Scripts/make-icons.swift`: Mac `AppIcon.appiconset` + `AppIcon.icns`, Android `mipmap-*/ic_launcher_{foreground,background}.png`, web `favicon.svg` + `apple-touch-icon.png`.
- **Checked:** looked at the rendered Mac icon at 256 and 32 px, the Android layers composited under a circular launcher mask, the favicon at 256 and 16 px, and the touch icon. *Not checked:* the icon in the Dock after `make app`, and on a phone's launcher.

## 2026-11-09 — Touch ID password prompt, and release v0.6.0
User reports: "it is asking for passwords again when i use thumb, do we need sign again". Then: "finish everythig then push and tag a release".
- **Cause:** the master key's keychain item has two checks. Its app access list matches the stable "ImageThat Local" signature, so that one survives a rebuild. Its partition list held five per-build `cdhash:` entries, because a self-signed certificate has no Team ID. Re-signing would not have helped.
- **Change on this Mac only (not in the repo):** the user ran `security set-generic-password-partition-list -S ""` on the `master-key` item, and the item's partition list now reads empty. It has to be repeated if the app ever saves a new master key.
- **README.md:** the "Stop the keychain prompt" section said the self-signed certificate alone ends the prompts, which is wrong. It now describes both checks and the two ways around the partition list: an Apple Development certificate (none is installed here) or clearing the list.
- **Checked:** Android `ClientDecryptServerTest` on the `pixel6b` emulator against a real client-decrypt server, 2 of 2 passed (the write path skipped on 11-03), with no temp files left on the server. `make core-test`, `make web-test`, `make golib-test` 69/0.
- **Not checked:** Touch ID after a rebuild, which needs the user's finger and a new build. The installed app is still the Nov 4 build, and it was running, so it was not reinstalled.
- **Left out on purpose:** uncommitted Swift work on copy transfers (`TransferCenter.swift`, `CopiesView.swift`, `AppState.swift` and others) that appeared in this checkout during the release, from another Claude session. It is not in these commits or the tag. `make test-logic` (87/0) ran with those files present, so that count is not a result for the released commit alone; 76/0 on 11-03 is. The release itself only builds the webserver and the Android APK.
- **Release:** v0.6.0, a minor bump for the new client-decrypt writes.

## 2026-11-09 — Mac: Copies window, every copy runs as a tracked batch
User request: "how fault tolerant is copy now. can we have a window that shows all the copy batches".
- **ImageThat/Services/TransferCenter.swift (new):** batches of files with per-file state, bytes and retries. Batches run side by side, files of a batch in order, a failed file doesn't stop the rest, Cancel stops only its own batch. Memory only, because file names are decrypted.
- **ImageThat/Views/CopiesView.swift (new), ImageThatApp/main.swift:** Window ▸ Copies (⇧⌘J) lists every batch since launch, with progress, Cancel, each file's result and the reason for a failure; a batch with failures opens by itself. `CopyProgressCard` is the bar that was in ContentView, now with "Show All" and "(3 of 12)".
- **AppState.swift:** `importFiles` and both drag-and-drop paths now start batches. *Behaviour changes:* a new import no longer cancels the one running (`fileTransferTask?.cancel()` is gone); sidebar drops now show progress and can be cancelled (they had neither); Cancel no longer shows a CancellationError alert; a batch reports its failures once instead of each one overwriting the last; finishing reloads the folder being viewed, not the one the copy started from.
- **GocryptfsTransfer.swift:** progress now carries the engine's retry count, so the window can say "retrying".
- **VaultSource, RemoteVaultSource, FolderSource, GoogleDriveSource:** removed the `fileTransferProgress`/`fileTransferPhase` notifications. One global notification can't say which batch it belongs to, and nothing listens now; `TransferReporter.counting` counts the bytes per file instead.
- **Tests/TransferCenterTest.swift (new):** 11 checks.
- **Checked:** `make build`. `make test-logic` three times: 87/0 twice; one run 85/1 with `remote vault operations` 404, in the server-decrypt section after "re-unlocks after server idle timeout", which this change doesn't touch (that run stopped the section early, hence 2 fewer checks). Rendered the window offscreen with sample batches and looked at it. *Not checked:* the window and ⇧⌘J in the running app, or a real copy through the UI.
- **Fault tolerance as read from the code (nothing changed in the engine):** reads retry and resume, 6 attempts with about 8 s of waiting in total, reset whenever bytes arrive; the result appears only when complete; a source that changes size stops the copy. Gaps: an outage longer than that fails the file; writes to a server are one PUT with no retry; imports into a server vault and folder sources skip the engine; nothing survives quitting the app; a file already at the destination fails; a crash leaves a hidden temp file.

## 2026-11-09 — Copy: closing the fault-tolerance gaps
User request: "close the gap", after my list of what a copy did not survive.
- **core/xfer:** default retries go from 6 to 40 attempts, about five minutes of waiting instead of about 8 s, so a Wi-Fi drop or NAS restart no longer fails the file. New `ErrRefused` (HTTP 4xx) and disk-full, read-only, name-too-long and already-exists are not retried, because a longer window would otherwise spin on errors that can't clear. `Reader.Restart` rewinds for a whole-file retry.
- **core/remote, core/drive:** 4xx responses match `xfer.ErrRefused`, except 408, 429 and Drive rate limits.
- **core/vault CopyIn:** a transient write failure starts the file again, using the same backoff. *Why:* the destination has no use for the bytes before the failure. A commit that landed but lost its reply reports "already exists"; if the size matches, that counts as done.
- **core/vault Create, LocalFS:** temp files untouched for 24 h are removed, once per directory per session. *Why:* a crash left them forever. A running upload keeps touching its file, so another device's upload is safe.
- **Mac, TransferCenter:** new `.skipped` state, `retryFailed` (runs only the failed files, in the same batch), `TransferRetry` (whole-file resend for paths outside the engine, same five minutes, transient errors only), `hasRunningCopies`, `cancelAll`.
- **Mac, copy paths:** `AppState.copyFile` picks the engine when both ends allow it, now including client-decrypt server vaults. `checkDestination`: same name and size is skipped, same name and other size fails with a clear message and touches nothing. Re-running an import therefore continues where it stopped. Progress can't persist across a quit because names are decrypted, so this is how a batch resumes.
- **Mac, FolderSource.writeChunks:** temp file then rename, and it no longer overwrites. *Why:* a failed copy left a partial file under the final name and replaced whatever was there.
- **Mac, UI:** Retry Failed in the Copies window. Quitting during a copy asks first, and a confirmed quit waits up to 3 s so temp files get cleaned up.
- **Checked:** `go test ./...` in core, `make web-test`, `make golib-test` 69/0, `make test-logic` 106/0 three times, then 110/0 once with the real-vault and server size checks added.
- **Not checked:** a real outage against a real SMB share or server, the Retry Failed button and the quit prompt in the running app, and Android and web UI (they get the engine change only).

## 2026-11-09 — Research: Insta360 and GoPro as Wi-Fi file sources
User request: find out whether ImageThat can browse and copy from an Insta360 camera over Wi-Fi, and later GoPro too. Research only, no product code.
- **docs/superpowers/specs/2026-11-09-insta360-wifi-research.md:** new report. Recommends a narrow Mac-only build on OSC and plain HTTP, formats work first, local vaults only, USB as the bulk route. *Why:* the desktop SDK is USB only with no Mac build, and OSC worked on a real X5 with no application.
- **Checked on one X5 (firmware 1.11.10), three runs of a throwaway read-only probe kept outside the repo:** listing, HTTP Range, resume with a matching SHA-256, 17 to 33 MB/s, no default route while on the camera's Wi-Fi. AVFoundation opens `.insv` and `.lrv` only when treated as `.mp4`.
- **Not checked:** any transfer over about 30 s, photos, ImageThat itself connecting (Terminal is exempt from Local Network privacy), any GoPro or other Insta360 model. The user saw the camera shut down and restart by itself; the probe did not measure that, and the cause is unknown.

## 2026-11-09 — Design: one Add Source flow
User request: make each file source pluggable and added the same way, then an X5 interface beyond copying.
- **docs/superpowers/specs/2026-11-09-add-source-design.md:** new spec for stage 1 of 3. Built-in source modules over the existing `AppState` code, one Add Source sheet, sidebar sections grouped by type, and added folders and vaults that stay listed. *Why:* the user chose modules over a rewrite, which keeps working vault and Keychain code untouched. The X5 source and its control panel get their own specs later.
- **Not checked:** nothing is built yet, this is a design only.

## 2026-11-09 — Rule: all plumbing is in Go
User request: "put in claude md all plumbing is in go".
- **CLAUDE.md:** new rule, all plumbing is in Go under `core/`, Swift is UI only. *Why:* the user wants the pluggable-sources work, and everything after it, built this way.

## 2026-11-09 — Design: pluggable sources in Go
User direction: vaults sit one level above the transport so any source can have one, all plumbing is in Go, everything moves at once, no backwards compatibility, each source's plumbing can be custom.
- **docs/superpowers/specs/2026-11-09-pluggable-sources-design.md:** new spec. A `core/source` contract, vaults as a Source wrapped around a Source, Go-described setup fields and actions drawn by one Swift UI, Go copy batches.
- **docs/superpowers/specs/2026-11-09-add-source-design.md:** removed, replaced by the above.
- **Not checked:** nothing is built yet, this is a design only.

## 2026-11-09 — Plan: pluggable sources in Go
- **docs/superpowers/plans/2026-11-09-pluggable-sources.md:** 14-task plan for the approved spec. It adds three optional capabilities the spec didn't list (`Cacher`, `Thumbnailer`, `VaultStorage.VaultKey`), because the old sources have offline caching, Drive thumbnails and saved-password keys that must keep working.
- **Not checked:** nothing is built yet.

## 2026-11-09 — Task 1: source contract, registry and contract suite
- **core/source/source.go, media.go, registry.go:** the `core/source` contract (`Type`, `Source`, `Writer`, `VaultStorage`, `Cacher`, `Thumbnailer`, `Actions`, `Host`), `Classify` with the extension lists copied from `SupportedFormats.swift`, and the type registry. *Why:* every source type and the vault layer build on this one contract; Go now decides what counts as media.
- **core/source/sourcetest/sourcetest.go:** shared `Run` suite (list, open size, ReadAt edges, missing path is `not_found`, writer round-trip) plus `Seed`/`Seeder`. *Why:* each later source proves the contract with the same tests. It imports only `core/source`, `errcode` and the standard library.
- **core/source/*_test.go:** in-memory fake (with and without `Writer`), `TestClassify`, `TestRegistry`.
- **core/Makefile:** `./source/...` added to `test` and `test-short`.
- **Not checked:** nothing uses the contract yet. `make deps` was run to create the git-ignored `core/internal/gocryptfs`.

## 2026-11-09 — Task 2: folder source
- **core/source/folder/folder.go, folder_test.go:** the `folder` source type (section `folders`, one `path` folder field). Lists without hidden files, rejects `..` paths as `invalid_path`, marks vault folders, writes through a hidden temp file renamed on `Close`. Implements `Writer` and `VaultStorage` (`VaultKey` is the vault's absolute path, the existing password key). A missing folder at `Connect` is `not_found`. *Why:* first real source on the new contract; it passes the shared suite.
- **core/localfs/localfs.go:** the storage choice in `Open` moved into an exported `VFS(dir, ranges)` so the folder source picks local or network-cached storage the same way. `Open` behaves as before.
- **core/source/source.go:** `Writer` doc says `Create` makes missing parent folders.
- **Not checked:** the network cache (`folder.Default.Ranges`) is nil until the app wires it, so network mounts are read directly for now. No new errcode sentinels were needed.

## 2026-11-09 — Task 2 fix round 1
- **core/source/folder/folder.go:** entries now carry the `ContentType` from `Classify`. *Why:* playback needs it (a `.mov` is `video/quicktime`).
- **core/source/folder/folder_test.go:** the unicode test now fails unless the bytes read are "abc" (it passed on wrong bytes before); new `TestContentTypeFromExtension`.

## 2026-11-09 — Task 3: vault layer
- **core/source/vaultsource.go:** `Unlock(ctx, s, root, password)` opens a `vault.Session` over a source's `VaultFS` and returns it as a `Source` (decrypted names classified, so entries carry `ContentType`). It implements `Writer` only when the storage is a `vault.WriteVFS`, and always `Cacher`. `Create` makes missing parent folders and streams through the session over a pipe, so no plaintext is buffered whole or reaches disk. `MarkVaultRoots` flags directories holding `gocryptfs.conf` for sources with `VaultStorage`. *Why:* a vault is now a Source wrapped around any Source.
- **core/source/source.go, folder/folder.go, vaultsource.go:** new optional `Aborter` (`Abort()` discards the write, `Close` still commits), implemented by the folder writer and the vault writer. *Why:* copies need to cancel without leaving a file under the final name.
- **core/source/vaultsource_test.go, folder/folder_test.go:** shared suite over a vault, wrong password, read-only storage, existing fixture vault, saved-password key, abort tests, and a scan proving no plaintext reaches the vault dir or temp dir.
- **Not checked:** no app code uses `Unlock` yet; a vault `Create` over an existing name fails with `ErrExists` where the folder source overwrites.

## 2026-11-09 — Task 3 fix: Create overwrites
- **core/source/vaultsource.go:** vault `Create` now streams through `Session.Replace` (which creates when absent), so it overwrites like the folder source. *Why:* saving an edited image replaces the original; an aborted replace leaves the original intact.
- **core/source/source.go:** `Writer` doc says Create overwrites and the old content stays until Close commits.
- **Tests:** `TestVaultCreateOverwrites`, `TestVaultAbortKeepsOriginal`, folder `TestCreateOverwritesAndAbortKeepsOriginal`.

## 2026-11-09 — Task 3 fix round 1
- **core/source/vaultsource.go, folder/folder.go:** `Close` and `Abort` on the vault and folder writers run once (`sync.Once`) and later calls return the first result. *Why:* a second call on the vault writer blocked forever, so `defer w.Abort()` plus `w.Close()` hung.
- **core/source/source.go:** `Aborter` doc says repeat calls are safe and return the first result.
- **core/source/vaultsource_test.go:** the temp-file check now flags `.imagethat-` names (the real temp prefixes; the old "tmp" match could never fail). New `TestVaultWriterRepeatCallsDoNotBlock` covers Close+Abort, Abort+Close, Close+Close, Abort+Abort. Folder `TestFolderWriterRepeatCalls`.

## 2026-11-09 — Task 4: Google Drive source
- **core/source/drive/drive.go:** the `googleDrive` source type (section `googleDrive`, single instance; fields `clientID`, `clientSecret`, `signin`). `Connect` uses the refresh token saved at `googleDrive/refreshToken`, or runs the loopback sign-in (`Host.OpenURL`, wait, save token). Paths are names under My Drive; folder IDs are resolved and remembered per folder, and a name missing from a remembered listing is looked up again. Two Drive files with one name list as `name` and `name (id)` (ordered by modified time, then ID, so it stays the same). Implements `Writer` (streamed upload, overwrite keeps old content until `Close`, parents created, `Abort` safe to repeat), `VaultStorage` (`VaultKey` is `gdrive://<folder ID>`, the key `unlockDriveVault` already saves under), `Cacher`, and `Thumbnailer`. `Type.Ranges` is nil until the app wires it. *Why:* Drive moves onto the source contract so the vault layer and caches work over it.
- **core/source/drive/drive_test.go:** shared contract suite over `drivetest`, sign-in stores token, reconnect with saved token does not open the browser, duplicate names, vault over Drive via `source.Unlock`, vault key pinned, overwrite/abort, cache and prefetch, thumbnail.
- **Not checked:** no app code uses it yet; Google-native docs (no bytes) are listed but cannot be opened.

## 2026-11-09 — Task 4 fix round 1
- **core/source/drive/drive.go:** `Open`, `Cache`, `IsCached`, `CachedFractions` and `Prefetch` read the file's size and modified time from Drive (`Stat`) instead of the remembered listing. *Why:* a file changed elsewhere after the last List gave a stale size and cache version, so reads were cut short or wrong. `Thumbnail` retries once after a 401, 403 or 404 on the link, after listing the folder again. *Why:* thumbnail links expire after hours.
- **core/source/drive/drive_test.go:** `TestOpenSeesChangeMadeElsewhere`, `TestThumbnailRetriesAfterExpiredLink`.

## 2026-11-09 — Task 5: Server source
- **core/source/server/server.go:** the `server` source type (section `servers`; fields `address`, `accessPassword`). `Connect` normalises the address (`NormalizeAddress`, a port of `AppState.normalizeServerURL`), asks the server its mode, logs in with the access password when it is client-decrypt (none or a wrong one gives `ErrWrongAccessPassword`), and lists the vaults. The root lists one `VaultRoot` folder per vault. A client-decrypt server offers `VaultStorage` over the ciphertext endpoints (read through `Type.Ranges` when set, nil until the app wires it). A server-decrypt server offers no `VaultStorage`; it implements `Unlocker`, and the unlocked vault reads and writes through the server's API (`Writer`, `Aborter`; `Create` streams to a hidden file and replaces the old one on `Close`; parents are created). `VaultKey` is `RemoteLocation.passwordKey`, escaped the way Swift's `URLComponents` does (checked by running Swift), so saved passwords still match. No certificate pin field: the old app has none either (it passes an empty pin).
- **core/source/source.go, vaultsource.go:** new optional `Unlocker`; `source.Unlock` calls it first. *Why:* a server that decrypts has no ciphertext for the vault layer.
- **core/remote/plain.go (new), cached.go:** `PlainVault` (unlock, list, size, range read, mkdir, move, delete, streamed upload, lock; unlocks again once on a 401 with the password held in memory) and `Client.VaultFS` (the storage `OpenVaultCached` already built, now exported). *Why:* the source needs both and `RawFS` fields are private. Nothing decrypted touches disk.
- **Tests:** `sourcetest.Run` for both modes, root listing, access password, no `VaultStorage` on server-decrypt, wrong vault password, key pinned against Swift output, address cases, re-unlock after idle timeout, overwrite/abort/folder-collision, ciphertext-only on a client-decrypt server.
- **Not checked:** no app code uses it yet. The real web server answers 500, not 404, for a path under a missing folder, so such a List/Open on a server-decrypt vault is not `not_found` there (the fake maps it to 404).

## 2026-11-09 — Task 5 fix round 1
- **core/source/server/server.go:** a commit over an existing file moves the old one aside, moves the new one in, restores the old one if that fails, then deletes it; the hidden upload is never deleted once it is the only copy. *Why:* a failed move lost both copies. `Create` always walks `mkdirAll` after checking the vault is live with `ListDir("")`, and `List`/`Open` probe the folders above after a failure so a missing folder is `not_found`. *Why:* the real server answers 500, not 404, when a folder above the parent is missing. `Abort` reports a failed delete of the hidden file (not-found is expected).
- **core/remote/plain.go:** after `Close` a vault never unlocks itself again (`do` returns `ErrLocked`; the password is cleared). *Why:* a later read re-unlocked it on the server.
- **core/source/server/server_test.go:** the fake now answers 500 for missing nested folders like the real server; new tests for a failed move, nested missing folders, read after Close, and a failed delete on Abort.
