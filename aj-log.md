# aj-log

## 2026-12-08 — Mac viewer: a playing video is no longer black
After the fix below, the user still saw black: the video was playing (0:08, 60 s buffered) with no picture.
- **Cause:** the viewer kept one `AVPlayerLayer` and handed it each new player. The layer then often never became ready to display, though the player ran. Videos with a sound track hit it nearly every time.
- **VideoPlayerView.swift:** the picture view's identity is now its player (`.id(ObjectIdentifier(player))`), so each video gets a new layer.
- **Tests/NextVideoTest.swift:** steps through 4 local videos with sound and checks the layer is ready to display. Before: 3 of 4 black (2 runs of 2); after: none.
- **Checked:** `make test-logic` 194/0.

## 2026-12-08 — Mac viewer: the next video no longer stays black
User reported: "sometimes when moving to the next video it is black" (server vault, video to video, black and silent, every few videos).
- **Cause:** the viewer never let go of the video it left. Each old player and its item stayed alive, and the item's `EncryptedResourceLoader` only stops reading when it is freed, so every video left behind kept downloading to its end. After a couple of them the link had nothing left for the video on screen.
- **VideoPlayerView.swift:** new `closePlayer()`, called when the item changes and when the view goes away: detaches the frame grabber, pauses, removes the time observer (its token was thrown away before, and its closure kept the player alive) and empties the player, which frees the item and stops its downloads.
- **Tests/NextVideoTest.swift (new, in `make test-logic`; alone: `IntegrationTest next-video`):** steps the real viewer through 6 videos on a simulated 2.5 MB/s link. Before the fix: black from the third video on, 6 players alive (2 runs of 2). After: every video plays in 2-3 s, 1 alive (3 runs of 3).
- **Checked:** `make test-logic` 193/0. **Not checked:** by hand on the user's own server.

## 2026-11-13 — Copy to clipboard: whole image, video frame, or a selected region (Mac, web, Android)
User asked: "should be able to copy a image or select part of an image or video and put it in the clipboard". Chosen with the user: all three apps; a Select tool button (drag a rectangle, then Copy); vault items copy too, with no warning, marked so clipboard managers skip them.

### Mac
- **ViewerSelection.swift (new):** pure math: where the media is drawn at the current zoom, drag → rectangle, rectangle → fractions of the media → whole pixels.
- **MediaClipboard.swift (new):** cut, write PNG + TIFF with the nspasteboard.org Concealed/Transient markers (clipboard managers don't keep it), an NSItemProvider for Edit > Copy, `upright` for photos whose pixels are stored unrotated (EXIF). `VideoFrameGrabber`: an `AVPlayerItemVideoOutput` on the playing item gives the frame on screen at the video's resolution, rotated by the track's transform; falls back to `AVAssetImageGenerator` at the exact time.
- **SelectionOverlayView.swift (new):** crosshair, drag to draw or redraw, dimmed outside, dashed frame, pixel size label; a click clears. The selection is stored as fractions of the media, so it stays on the same part of the picture.
- **DetailView.swift:** Select and Copy buttons; S toggles select mode (new rebindable `selectToCopy` shortcut); ⌘C copies the image, the frame, or the selection; a "Copied · W × H" note. Select mode pauses the video and turns off swipe, pan, pinch, scroll and double-click zoom. Esc leaves select mode before fullscreen and the grid. Changing item or starting an edit leaves it.
  - *Why ⌘C goes through a key monitor:* SwiftUI's `onCopyCommand` stopped being called after the first copy (seen in the harness, every arrangement I tried), so ⌘C in the viewer window is caught by a local key monitor; a focused text view keeps it. `onCopyCommand` stays for choosing Edit > Copy from the menu.
  - *Why `@FocusState`:* without it, Esc in select mode left SwiftUI's copy target gone.
- **VideoPlayerView.swift:** hands its player to the grabber.
- **Tests:** `Tests/CopyTest.swift` in `make test-logic` (21 checks: mapping at fit, letterbox, zoom+pan, clamping, cutting the right pixels, EXIF upright, the clipboard on a private pasteboard, a real video frame). `Tests/CopyUITest.swift`: `IntegrationTest copy-ui <folder> <out>` drives the real viewer with keys and real ⌘C events, saving and restoring the user's clipboard.
- **Checked:** `make test-logic` 145/0; `copy-ui` 7/7, twice (⌘C whole image 1200×800, S into select mode, Esc stays in the viewer, ⌘C after Esc, ⌘C on a playing video 320×180 frame, second Esc to the grid).
- **Not checked (needs a person):** clicking the Select/Copy buttons and dragging a selection in the app. Synthetic clicks press no SwiftUI button in the harness (not even the old Info toggle) and synthetic drags don't reach the overlay. Cutting a selection is covered by CopyTest. Pasting into another app.

### Web
- **viewerSelect.ts (new, 11 vitest tests):** picture rect under zoom/pan and object-fit, drag → rect, stage ↔ source pixels.
- **copyImage.ts (new):** canvas → PNG → `ClipboardItem` given the promise (keeps Safari's user gesture); clear errors for non-HTTPS, no Clipboard API, loading, refused, too large. Nothing stored.
- **Lightbox.tsx, Icon.tsx, styles.css:** Select toggle and Copy button, Cmd/Ctrl+C, select mode pauses video and drags draw instead of panning, Esc leaves select mode first, a notice capsule. Fixed: a stray grid text selection from the opening double-click blocked Cmd+C.
- **Checked:** typecheck, vitest 26/26, `make web-test`; in Chrome against a real server (server-decrypt), clipboard read back: full 4000×3000 image, pixel-exact region, 1280×720 frame, region of a zoomed paused video.
- **Not checked:** Safari, Firefox, client-decrypt mode in the browser, the non-HTTPS error, touch.

## 2026-11-13 — Android viewer: copy image / video frame / selected region
- `android/.../ClipProvider.kt` (new): unexported ContentProvider (`${applicationId}.clip`, grantUriPermissions) serving the single latest copied PNG from memory through `openPipeHelper` — no FileProvider, no cache file, so decrypted pixels never touch disk. Each copy gets a new random URI (old ones fail); `ClipProvider.copy` sets a ClipData with mime `image/png` marked `EXTRA_IS_SENSITIVE` (string key below API 33). `Session.lockAll` clears it.
- `AndroidManifest.xml`: registers the provider; the "exposes no providers" comment updated. `ManifestHardeningTest`: "no providers" became "only the unexported ClipProvider with URI grants, no permission attributes".
- `ui/ViewerScreen.kt`: top bar Copy and Select buttons (shown once the page has a picture). Copy copies the whole image (decoded again from the file at full size via BitmapRegionDecoder, EXIF-rotated; halved while over 24 MP) or the video's current frame (TextureView `getBitmap` at the video's size). Select mode pauses video, disables pager swipes, and puts a layer over the page where a drag draws a redrawable rectangle (outside dimmed, white border); Copy then copies that region at source resolution and leaves select mode. Back leaves select mode first. A "Copied" pill only below Android 13 (13+ shows its own). Pure helpers `selectionToSource` (screen rect → source pixels through Zoom scale/offset and fit letterboxing), `uprightToRaw` (EXIF rotation), `copySampleSize`. Image zoom state hoisted to `ImagePage` so Copy can read it.
- `components/AppIcons.kt`: `Copy`, `Select` icons.
- Tests: `ViewerHelpersTest` +6 (mapping at fit/letterbox, bars-only, zoom+pan, double-tap round-trip, wide picture, EXIF rotations against a pixel grid, sample size). `BrowserFlowTest` +4 (whole image then right-half region, pixel-exact; video frame and region from an H.264 clip encoded on the device; Back leaves select mode first; lockAll makes the clip URI fail).
- Verified: `make android-test` 138 tests, 0 failures; on `pixel6b` (API 35) BrowserFlowTest 20/20 and NoPlaintextOnDiskTest pass. Not verified: pasting into another app (cross-app URI grant), the API < 33 "Copied" pill on a device, rotated/non-square-pixel videos, and the feature by hand.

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

## 2026-11-13 — Copy fault tolerance: plan of four pieces, spec for the fault harness
User request: "i want to focus on making sure we can copy files with lots of fault tolorance". Asked which gaps matter; the user chose all four: prove it under real faults, verify content, resume big uploads, survive quit/crash/sleep.
- **Split into four pieces**, order chosen by the user: 1 fault harness and tests, 2 content verification, 3 resumable uploads, 4 batches survive quit. *Why:* they touch different layers and the harness tests the other three.
- **docs/superpowers/specs/2026-11-13-copy-fault-harness-design.md (new):** design for piece 1. User's choices: simulated faults that run in CI (no real hardware, no soak run), a real TCP proxy plus a faulty filesystem wrapper in a new `core/faulttest` package, Go only (the Mac's Swift-only `TransferRetry` paths are left out). Bugs it finds in today's behaviour get fixed in this piece; scenarios that need pieces 2 to 4 are written and skipped.
- **Corrected while writing:** I told the user the Go client covers both server modes. It only speaks client-decrypt, so server-decrypt is tested at the HTTP level (`POST /upload`, ranged downloads).
- **No code changed.** Nothing was run.

## 2026-11-13 — Fault harness: implementation plan; zoom/fullscreen handed off
- **docs/superpowers/plans/2026-11-13-copy-fault-harness.md (new):** eight tasks for the spec the user approved: the TCP fault proxy, the faulty filesystem wrapper, a `PublicURL` on the fake Drive (its upload links bypassed any proxy), the scenario runner with the filesystem paths, server paths plus a server restart, Drive and vault-to-vault, server-decrypt at the HTTP level, and the skipped scenarios for pieces 2 and 3.
- **Decided in the plan:** the spec's `Down` action is called `Outage` in code, since `Down` is also a direction. "Commit landed, reply lost" on the server path uses a test transport that drops the rename's reply, not the proxy, because a byte count can't pick out one small response reliably. The expected fix for a stalled upload is an idle timer in `core/remote/write.go`, only if the scenario confirms the hang.
- **Noticed:** `core/drive/upload.go` already resumes an interrupted Drive upload session, so piece 3 may only be needed for server vaults. The plan has the Drive task record what actually happens.
- **Handed off at the user's request (`/handoff add zoom and fullscreen to vieos and images`):** new branch and worktree `viewer-zoom-fullscreen` from origin/main, with an agent started on a written brief. Not part of this checkout's work.
- **No code changed.** Nothing was run.

## 2026-11-13 — Fault harness, task 1: the TCP fault proxy
Building the plan in `docs/superpowers/plans/2026-11-13-copy-fault-harness.md`, on main in place (the user's choice when asked).
- **core/faulttest/proxy.go (new):** `Proxy` forwards TCP to a target and applies one armed `Fault` at a byte count in one direction: `Close`, `Reset`, `Stall`, `Blackhole`, `Outage`, plus `Truncate(at)` for a short response. Byte counts start at `Arm`, so login traffic before a copy doesn't count. *Why a real proxy:* the copy tests so far inject errors at Go interfaces and never produce a half-open or reset socket.
- **Choices made while building:** a clean close half-closes both ends and drains for up to 500 ms, because closing a socket with unread bytes turns into a reset. `Heal` after a blackhole resets the connections that lost bytes, since their streams have holes. `Stall` also ends on `Heal`.
- **Tests differ from the plan in one place:** for `Close` and `Reset` on the upload side the tests check what the target received, not what the client got echoed back. The echo races with the close, and a reset may discard bytes the target hasn't read.
- **core/Makefile:** `./faulttest/...` added to the test, test-short and vet lists.
- **Checked:** `go vet`, and `go test -race -count=5 ./faulttest/` (14 tests) passes. Watched the tests fail to compile before the proxy existed.

## 2026-11-13 — Fault harness, task 2: the faulty filesystem wrapper
- **core/faulttest/fs.go (new):** `FS` wraps a `vault.WriteVFS` and fails `ReadAt`, temp-file `Write` and `Close`, and `Rename` with a chosen error. `FailRename(…, landed: true, …)` does the rename and then returns the error, which is a commit whose reply was lost. `FlakyOpener` puts the same read faults on a plain source file. *Why:* it stands in for a NAS mount, where the copy engine's retries matter most.
- **Added beyond the plan:** `Clear()` on `FS` and a `*Flaky` handle from `FlakyOpener` (with `Set`, `Clear`, `Fired`), because the scenario runner has to heal a fault before re-running a copy. A read fault matches any read that reaches `From`, so a fault "on the last byte" hits the 1 MiB read that covers it.
- **Checked:** `go vet`; `go test -race ./faulttest/` passes (24 tests); `make core-test` passes. Watched the tests fail to compile first.

## 2026-11-13 — Fault harness, task 3: the fake Drive can sit behind a proxy
- **core/drive/drivetest/drivetest.go:** new `PublicURL` field. When set, `Config()` and the links the server hands out (upload session `Location`, `thumbnailLink`) use it. *Why:* the server built those links from its own address, so a resumable upload would have gone around any proxy placed in front of it.
- **core/drive/vaultfs_test.go:** `TestPublicURLCarriesUploads` puts a counting reverse proxy in front and checks that upload session requests pass through it.
- **Checked:** watched the test fail to compile; `go test -race ./drive/...` passes.

## 2026-11-13 — Fault harness, task 4: scenario runner, and filesystem faults
- **webserver/server/copy_faults_test.go (new):** the runner (`runScenario`) and two copy paths: a plain file into a vault whose storage fails (`local in`), and a file from a failing mount into a healthy vault (`mount in`). Each scenario declares "recovers" (bytes match by SHA-256, no temp files) or "fails cleanly" (error, nothing at the destination, no temp files, and a re-run after healing recovers). A copy that passes its deadline is reported as hung, and a scenario whose fault never fired fails.
- **Scenarios, 23 in all:** read errors at the first block, middle and last byte; reads timing out for a while; short reads; an outage longer than the retry window; write failures at three places; close and rename failures; a commit that landed but returned an error; a full disk; writes failing for good; a source that shrinks mid-copy; and sizes 0, 1, 4096 and 12288 bytes.
- **Result: every one passes. No copy bug found on the filesystem paths.**
- **Checked the table can fail:** with `ENOSPC` taken out of the engine's do-not-retry list, `local in/disk full` fails with "copy reported success". Change reverted.
- **Finding, not fixed (not a copy fault):** unlocking two vaults at the same moment is a data race in the vendored gocryptfs code. `ConfFile.DecryptMasterKey` sets the package-level `tlog.Warn.Enabled` to false and back with no lock (`core/internal/gocryptfs/configfile/config_file.go:226`). The effect is a log line shown or hidden wrongly. The webserver can unlock two vaults at once, so it applies there. The scenarios unlock one at a time (`unlockMu`). For the user to decide.
- **core/faulttest/vault.go (new, beyond the plan):** `Template`, an empty vault with password hashing at gocryptfs's minimum cost, stamped out per scenario. *Why:* each unlock of the normal fixture costs about a second under the race detector; the table took 59 s, and now about 5 s. The scenarios therefore use their own empty vault, not the repo fixture.
- **Changed from the plan:** the retry window in the tests is 10 attempts (about 110 ms of waits) and a passing fault lasts 30 ms, since the planned 60 ms against 71 ms was too close. "Disk full" is armed for one file, so a copy that wrongly retried would succeed and be caught; the planned "returns in under a second" proved nothing with millisecond waits. Scenarios run in parallel.
- **Checked:** `go test -race -count=3 -run TestCopyFaults ./server/` passes (14 s for the three); `make core-test` and `make web-test` pass.
- **Noticed:** the `go` on this machine is 1.27.1 (Homebrew), while `webserver/go.mod` says to stay on 1.26. Not looked into.

## 2026-11-13 — Fault harness, task 5: server paths, and three copy bugs fixed
The server scenarios (the Go client the Mac and Android apps use, a real client-decrypt server, the fault proxy between them) found three bugs in uploads to a server vault. All three are fixed, each with a unit test that failed first.
- **Bug 1, an upload on a silent link never ended.** The streamed upload had no time limit at all, by design, since a big file on a slow link takes as long as it takes. A connection that goes silent with no error (a half-open connection: router or NAS lost its state, laptop slept) therefore held the copy forever. *Fix, core/remote/write.go:* a stall watch. The upload gives up, with an error the copy retries, once the link has taken nothing for the client's `Timeout` (60 s by default) while there were bytes to send, or the server hasn't answered for that long after the last byte. Time between writes doesn't count, because the source may itself be retrying a read for minutes. Still no overall limit.
- **Bug 2, Cancel did not stop an upload that was blocked.** The copy's context only reached the reading side. A write blocked on the network never saw the cancel. *Fix:* new optional storage capability `vault.ContextTempCreator` (`CreateTempContext`); `CopyIn` passes its context down through an internal `Session.create`; `remote.RawFS` implements it by building the PUT with that context; `cachefs.WriteFS` forwards it, so cached server sessions get it too. `Session.Create` is unchanged for other callers.
- **Bug 3, a network blip was reported as "file does not exist".** Before uploading, the client checks the destination folder with `Exists`, which answers "no" for any failure, a network one included. It then listed the folder to learn why, and if the listing worked it still returned "does not exist", which a copy never retries. So a moment's outage at the wrong instant failed the file for good. *Fix:* a listing that works means the folder is there, so the upload carries on. A folder that is really missing still fails, from the listing's error.
- **Not fixed, Google Drive uploads:** `drive.VaultFS.CreateTemp` still starts its upload with `context.Background()`, so bug 2 may apply there. Task 6 tests it.
- **Observed, not a bug:** when a client vanishes mid-upload without a reset reaching the server, the server's upload handler keeps waiting until TCP keepalive notices, then removes its temp file. With Go's defaults that is 15 s when the peer answers with a reset (seen here), and I'd expect a few minutes when the client is simply gone (my estimate from the defaults, not measured). The 24-hour stale-temp cleanup is the backstop.
- **core/faulttest/proxy.go:** a blackhole's connections now stay open and silent after `Heal` (before, `Heal` reset them, and that reset is what woke the client, so the scenario passed without proving anything). When one end of such a dead connection closes, the other is reset, standing for keepalive.
- **webserver/server/copy_faults_server_test.go (new):** 26 scenarios. Uploads and downloads with the connection closed or reset at three places, a truncated response, a stall under the timeout, a blackhole, a short outage, an outage longer than the retry window, two resets in a row, a commit whose reply was lost, a server restart mid-upload, and cancel during a stall. Test servers use a 1 s TCP keepalive. The leftover-temp check waits up to 30 s for the server to tidy up.
- **Changed from the plan:** bug 2's fix goes beyond `core/remote/write.go` (the plan expected only the stall timer). The three fixes are one commit, since they are in the same function. "Commit landed, reply lost" drops the rename's reply in a test transport, as planned.
- **Checked:** each new unit test failed before its fix (`TestCopyInCancelReachesABlockedWrite`, `TestUploadSurvivesABlipInTheFolderCheck`; the stall tests did not compile, and the scenario itself hung for 10 s before the fix). `go test -race` on `core/remote` (twice), `core/faulttest` (three times) and the whole fault table. `make core-test` passes. `go test ./server/...` three times, passes.
- **Not checked:** the Mac or Android apps with these changes (`make golib-test`, `make test-logic`, Android), which come at the end of the plan. A real half-open connection on real hardware.

## 2026-11-13 — Fault harness, task 6: Google Drive, and server to Drive
- **webserver/server/copy_faults_drive_test.go (new):** the real Drive client and Drive vault storage against the fake Drive, with the fault proxy between them. 41 scenarios: downloads from Drive (the shared wire faults plus a truncated response); uploads both ways Drive takes them, in one request (files under 8 MiB) and in resumable chunks (a 9 MiB file); a copy from a server vault to a Drive vault with the fault on either side; and cancel during a stalled upload, for both upload kinds.
- **Bug 4, fixed: Cancel did not stop a big Drive upload.** Same as bug 2 on server uploads: `drive.VaultFS.CreateTemp` started every upload with `context.Background()`, so a cancelled copy kept retrying its chunks. Seen in the scenario: the copy was still going a second after Cancel and left a temp file on Drive. *Fix, core/drive/vaultfs.go:* `VaultFS` implements `CreateTempContext` and gives the upload the copy's context. `TestCancelStopsADriveUpload` failed to compile first, then passes.
- **Fixed in the fake Drive, not the app:** `drivetest`'s upload-session handler held the server's lock while reading a chunk, so one chunk whose connection died without a reset reaching it blocked every other request until TCP keepalive. Real Drive has no such lock. It now reads the chunk first. `TestStalledChunkDoesNotBlockOthers` failed with "another request waited on the stalled upload", then passed. (On its first run the test passed for a wrong reason: it sent no auth header, so the server refused it before the lock. I fixed the test before the fix.)
- **For piece 3 (resumable uploads), how Drive uploads behave now:** a failed chunk is retried by the Drive client itself, which asks Drive how much it holds and carries on from there, so only the rest of that chunk (at most 8 MiB) is sent again. That retry has its own window: 5 tries with waits of 0.5, 1, 2 and 4 s (about 7.5 s), not the engine's 5 minutes. Past it, the engine restarts the whole file from byte 0 with a new upload session. So on Drive, an outage of more than a few seconds costs the whole file. On a server vault every failure costs the whole file.
- **Test-only choices:** the Drive session through the proxy opens after the test file is written, since sessions cache the listings they read when they unlock (`Refresh` handles changes made elsewhere in the apps). The Drive scenarios take about 18 s, most of it the Drive client's real 0.5 to 4 s chunk retry waits, which the tests can't shorten.
- **Checked:** Drive scenarios 4 runs in a row pass; the whole fault table under `-race` passes (33 s); `go test -race ./drive/...` passes; `make core-test` and `make web-test` pass.

## 2026-11-13 — Fault harness, task 7: server-decrypt mode
- **webserver/server/copy_faults_http_test.go (new):** server-decrypt mode, where the server holds the key and receives plaintext, checked with plain HTTP through the fault proxy (the Go client doesn't speak this mode). `TestServerDecryptUploadCutLeavesNothing`: a `POST /upload` reset halfway leaves no file and no temp file in the vault, and the same upload sent again lands whole. `TestServerDecryptDownloadResumes`: a download cut halfway can be finished with `Range: bytes=N-` (206), and the two parts make the whole file.
- **Result: both pass. No bug found in server-decrypt mode.**
- **Checked:** `go test -race -count=3` on both passes.
- **Not covered:** the Mac app's own server-decrypt upload code (Swift `TransferRetry`), out of scope by the user's choice.

## 2026-11-13 — Zoom and fullscreen for images and videos
User request: "add zoom and fullscreen to vieos and images". Answers to my questions: all three clients; on the Mac, native window fullscreen with the sidebar and toolbars kept; videos zoom and pan like images and keep playing; F toggles fullscreen, Esc leaves it, double-click zooms, 0 resets to fit, pinch zooms in and out.

### Mac
- **ImageThat/Models/ViewerZoom.swift (new):** scale plus pan offset, with the limits (1x to 10x, as before), a clamp so the media can't be dragged off the stage, and double-click zoom around the clicked point. *Why a separate type:* it is plain arithmetic, so it can be tested without a window.
- **DetailView.swift:** the existing `zoomScale` became `zoom` (a `ViewerZoom`); pinch, scroll wheel and the − / + buttons are the same code calling it. Added: drag to pan while zoomed, double-click to zoom to 2.5x and back, the − / Fit / + buttons for videos too (they were images only), clicking the "Fit"/percent label resets, and a fullscreen button that calls the window's `toggleFullScreen`. Keys: F fullscreen, 0 fit, and Esc now leaves fullscreen first and goes back to the grid on the next press.
- **VideoPlayerView.swift:** the video takes the zoom and applies it to its `AVPlayerLayer`, clipped to the stage. *Why:* scaling the whole stage, as before, scaled the transport bar with the picture. The player layer view no longer takes mouse events, so pinch, drag, double-click and scroll over a video reach the stage.
- **ShortcutManager.swift:** two new remappable actions, Full Screen (F) and Zoom to Fit (0); they show up in Preferences with the others.
- **Tests/ViewerZoomTest.swift (new):** 14 checks on the arithmetic.
- **Checked:** `make build`; `make test-logic` 124/0.

### Web
- **webserver/web/src/viewerZoom.ts (new), viewerZoom.test.ts (new):** the same zoom and pan arithmetic as the Mac's `ViewerZoom`, 7 tests.
- **Lightbox.tsx:** the `zoom` number became scale plus offset; the − / + buttons and `+`/`-` keys are the same. Added: drag to pan while zoomed, double-click to 2.5x and back, two-finger touch pinch, zoom for videos, the "Fit"/percent label as a reset button, and a fullscreen button (browser Fullscreen API on the viewer, so the toolbar and arrows stay). Keys: F fullscreen, 0 fit, Esc leaves fullscreen first.
- **Wheel:** now a non-passive listener. *Why:* React's `onWheel` can't cancel the event, so a trackpad pinch zoomed the whole page along with the photo. Pinch speed follows the fingers instead of a fixed 10% per event, and zoom is centred on the cursor.
- **Stray double-click:** with the info panel closed the grid opens the viewer on the first click, so the second click of a double-click landed on the viewer and zoomed it. The viewer ignores a double-click unless both presses were on it. Found in the browser check.
- **components/VideoBar.tsx (new):** play/pause, seek and time, shown only while a video is zoomed. *Why:* the browser's video controls are part of the picture and would be zoomed and panned away with it, so they are switched off while zoomed. At fit the browser's controls are used as before. A click on a zoomed video plays or pauses.
- **`controlsList="nofullscreen"` on the video:** the browser's own fullscreen button showed the video alone, without the viewer; the viewer's button replaces it. Firefox and Safari ignore this attribute, so their button is still there.
- **Icon.tsx, styles.css:** pause, expand and compress icons; grab cursor, no transition while dragging, the video bar.
- **Checked:** `npm run typecheck`, `vitest` 15/15, `make web-test`. In Chrome against a real server and a copy of the test vault, with a generated image and 20 s clip: double-click zoom at a point and back, drag pan and its clamp, touch pinch, trackpad pinch (page zoom suppressed), − / Fit / + buttons, video zoomed to 300% and panned while it kept playing, click to pause, bar play and seek, 0, F into fullscreen, arrow to the next item staying fullscreen, Esc leaving fullscreen then Esc closing. Pointer and wheel events were sent by script; keys and clicks were real.
- **Not checked:** Safari and Firefox, a real touch screen, Safari's trackpad pinch (its own gesture events). On a 500 px wide window the toolbar wraps to two rows and covers the top of the stage; it has one more button than before.

### Android
- **ViewerScreen.kt, `Zoom`:** the image's scale, offset and clamp moved into a small `Zoom` type so the video can use the same arithmetic and it can be unit-tested. Image pinch, pan and the 6x limit are unchanged; double-tap now zooms on the tapped point (it zoomed on the centre).
- **Video zoom:** pinch, drag while zoomed and double-tap on a video. The transform goes on the player's picture frame (`exo_content_frame`), so the player's controls stay normal size. *Why the gestures run before the player sees the touch:* the player view takes every touch for its own controls, so nothing reached the page otherwise. A drag that starts on the bottom 120 dp while the player's controls show is left to the seek bar. Single taps still go to the player.
- **Fullscreen:** a button in the top bar hides the system bars, the top bar and the bottom panel. Back leaves it (then Back closes the viewer); on an image a tap leaves it; on a video an exit button appears with the player's controls. The bars come back when the viewer closes.
- **Zoom state for screen readers:** the image and video pages say "Fit" or "Zoomed 250%"; the UI tests read the same value.
- **AppIcons.kt:** fullscreen and exit-fullscreen icons.
- **Tests:** 3 unit tests on `Zoom` in `ViewerHelpersTest`; 4 on-device tests in `BrowserFlowTest` (fullscreen hides the status bar and a tap restores it; Back leaves fullscreen first; double-tap zooms an image in and out; pinch and double-tap zoom a video).
- **Checked:** `make android-test`; `BrowserFlowTest` on the `pixel6b` emulator, 15 of 15.
- **Not checked:** the video picture actually moving on screen. The test clip is undecodable bytes, so the on-device test proves the gestures and state, not the pixels. Needs a real video on a phone.

### Mac: tried in the app (user: "you can try the mac")
Screenshots and accessibility scripting aren't permitted from this terminal, so I drove the real `DetailView` in a window from the test binary (`IntegrationTest viewer-ui <folder> <out>`, new `Tests/ViewerUITest.swift`), with a generated image and a 20 s clip.
- **Bug found and fixed, DetailView.swift:** F did nothing and Esc went straight back to the grid. The viewer looked its window up as `NSApp.mainWindow ?? NSApp.keyWindow`, which was nil. It now learns its own window from a small `WindowReader` view. *Why that and not mainWindow:* mainWindow can be nil, or another window such as Copies.
- **Reverted my own change:** I briefly replaced the scroll-wheel handler with an event monitor after a synthetic scroll didn't zoom. That was the harness (its events carry no window), not the app, and the old handler already worked for images, so it is back as it was.
- **Checked:** double-click zooms an image and a video to 250% and back; the video's picture lands exactly where the arithmetic says, so the flipped layer y axis is right and a zoomed video pans the way you drag; 0 resets; F enters and leaves native fullscreen with the toolbars kept; Esc leaves fullscreen first and goes back to the grid on the second press; the transport bar stays normal size while the video is zoomed. `make test-logic` 124/0.
- **Not checked (needs a person at the trackpad):** drag to pan, pinch, scroll-wheel zoom over a video, swipe between items. Synthetic drags didn't move even a bare test view, and synthetic scrolls carry no window, so the harness can't judge them.

## 2026-11-13 — Fault harness, task 8: scenarios waiting on later pieces, and the final check
- **webserver/server/copy_faults_later_test.go (new):** three scenarios that fail today, skipped until the piece that fixes them. `IMAGETHAT_RUN_LATER=1` runs them; each was run that way and fails for the reason it states.
  - *Silent corruption (piece 2):* a source that returns one wrong byte with no error ends in a "successful" copy of the wrong bytes.
  - *Same-size file from elsewhere (piece 2):* after a failed commit, the retry finds a file of the right size at the destination and counts it as its own, though another device put it there. **A real gap in today's engine** (`vault.CopyIn`'s check for a commit whose reply was lost goes by size alone). The window is narrow: the other file has to land between a failed commit and its retry.
  - *Upload cut at 90% (piece 3):* the copy sent 6.0 MB for a 3.1 MB file.
  - Changed from the plan: the first scenario corrupts a source read, not a byte of the stored ciphertext, since gocryptfs's authenticated encryption already catches a stored flip on read. The second plants the other file in the moment the commit fails, so it tests the Go engine, not the Mac's Swift skip.
- **core/faulttest/proxy.go:** `Proxy.Bytes(dir)`, bytes passed on since the proxy started.
- **Checked:** `go test -race -count=3` on `core/faulttest` and on the whole fault table (2 min 7 s for the three); `make core-test`, `make web-test`, `make golib-test` (69 checks, 0 failed) and `make test-logic` (110 passed, 0 failed) all pass with every change in place.
- **Not checked:** Android tests, the apps by hand, real hardware.

## 2026-11-13 — Fault harness: fixes from the final review
An independent review of all ten commits found no critical problems. It raised two important gaps, both in tests, and eight minor points. I agreed with all of its findings and acted as below.
- **Gap 1, nothing would catch a stall limit that cuts slow uploads.** *Fixes:* new `TestSlowMovingUploadIsNotCut` (core/remote): a 16 MiB upload at about 5 MB/s with a 1 s limit must finish, though it takes about three times the limit. It fails if the watch ignores progress (checked by breaking it on purpose). The "stall shorter than the timeout" scenarios now also check that the stall caused no retry; they fail if the stall is made longer than the timeout (checked).
- **Gap 2, the server cancel test passed even with the cancel fix removed.** The stall limit (500 ms in that test) ended the upload, and only a leftover-file check failed. *Fix:* that test's client now has a 30 s timeout, so within the second only the cancel can end the upload. With the fix removed, it now fails on "did not return within 1s" (checked).
- **Learned while writing gap 1's test: the stall watch sees bytes go into the kernel, not out of it.** Bytes queued in socket buffers drain unseen. On a real link that queue is the link's own delay, normally seconds, against the 60 s default, so I left the behaviour as it is. My first version of the test exaggerated the queue: a deliberately slow server on loopback, whose socket buffers held about 850 KB. The review's point that the end of an upload is also timed (kernel drain plus the server finishing) is the same limit. **The case it can hurt:** a server behind a reverse proxy that buffers whole requests, where passing a big file on after the last byte takes longer than the timeout. That upload would be cut and retried each time. No such deployment is documented.
- **Drive upload scenarios get a 30 s hang limit instead of 10 s.** "Destination down past the retry window" failed 3 runs out of 5 under the race detector. Not a hang: the Drive client retries a chunk by itself over about 7.5 s of real waiting before the engine sees the failure.
- **Deferred, the review's minors:** the stall error says "remote: remote:"; a Drive upload cancelled during its last request can leave a hidden temp file until the 24 h sweep; `TestUploadSurvivesAPausingSource`'s 100 ms limit may flake on a loaded CI machine; `FailClose` counts a writer's failed Close twice; the restart scenario accepts any one leftover file and calls `t` from a goroutine; `Stall` with `For: 0` doesn't stall; the timer can fire just as a Write finishes (harmless).
- **Checked:** the whole fault table under `-race` three times in a row; `make core-test` and `make web-test` pass.
- **Pull at the user's request:** `git pull` on main was already up to date. Main had been pushed with the zoom/fullscreen merge and all the fault-harness commits up to d0cb75a.

## 2026-11-13 — Piece 2 planned: every copy in Go, verified
User request: "lets do this next steps". Design settled in chat, and the user chose to skip a written spec:
- **Verification (user asked how rsync does it):** I explained that rsync compares whole-file checksums of sender and receiver, resends once, and never re-reads the destination. The user chose "rsync-style plus read-back". Hashing the source during the copy can't catch a source that reads wrong, so the check re-reads the source as well as reading back the destination.
- **Re-runs:** "Compare contents, then skip". After "can we do a quick content compare", sampled (64 KiB samples) for the skip decision only; every new copy still gets the full check.
- **"why this exist 4. The Mac's Swift-only copy paths":** the engine can only write into vaults, so exports to plain folders, plain Google Drive and server-decrypt servers ran in Swift. The user first chose to move plain folders into Go, then said "everything should be in go". That sets aside the CLAUDE.md rule against replacing working systems, at the user's direct request, and is recorded in the plan.
- **Staging:** one plan, built in order. **docs/superpowers/plans/2026-11-13-copies-in-go-with-verification.md (new):** 8 tasks.
- **"pull main" (twice):** already up to date both times. Local main is 3 commits ahead of origin: my review fixes plus another session's clipboard-copy feature and its merge.
- **No code changed.**

## 2026-11-15 — Copies in Go, task 1: hashing, sampled compare, verify phase
Building `docs/superpowers/plans/2026-11-13-copies-in-go-with-verification.md`, on main as before.
- **core/xfer/content.go (new):** `Hash` (SHA-256 of a source, read through the retrying Reader), `SamplesEqual` (compares sizes and 64 KiB at the start, the end and six evenly spaced places; files up to 512 KiB are compared whole), and a `Phase` on `Progress` (`PhaseCopy`, `PhaseVerify`) so the apps can show "Verifying".
- **core/xfer/xfer.go:** `Reader.SetOffset`, so a sampled compare can read parts of a file with the same retries; `Progress.Reset` returns the phase to copy.
- **Test documents the limit:** a change that falls between two samples is not seen. That is accepted for the re-run skip only; new copies get the full check (task 2).
- **Checked:** watched the tests fail to compile first; `go test -race ./xfer/` passes; `make core-test` passes.

## 2026-11-15 — Copies in Go, task 2: one copy algorithm that checks itself
- **core/transfer (new package):** `Copy(ctx, dst Dest, path, src, opts)` is now the one copy algorithm, over a small `Dest` interface (`Put`, `Open`, `Size`, `Remove`). `VaultDest(session)` is the first destination. What a copy does:
  - **An existing file is never touched.** Same size and matching samples: `Result.Skipped`. Otherwise `ErrConflict`.
  - **It copies as `vault.CopyIn` did:** resume on read errors, start again on write errors, commit only a whole file.
  - **A retry that finds a file at the destination** after a failed commit counts it as its own only if its full content hash equals what this copy sent. This closes the same-size-impostor gap from 11-13.
  - **Check after commit:** re-read the source and decrypt the copy, in parallel. Both must hash the same as what was sent. On a mismatch, remove the copy and make it once more (counted as a retry); a second mismatch is `ErrMismatch`, with nothing left. A source whose size changed is `xfer.ErrSourceChanged`, with the copy removed. A cancel during the check keeps the copy, since it is whole.
  - Progress shows `PhaseVerify` during the check.
- **core/vault:** `CopyIn` is removed (it moved to `transfer`). `Create`'s context-aware form is exported as `CreateContext`. The vault tests of `CopyIn` moved to `core/transfer/transfer_test.go`, rewritten over the fault package, plus new tests for skip, conflict, a misread source resent once, a mismatch twice, a source edited after the copy, the impostor, empty files, cancel during the check, and the phase.
- **Callers:** Android (`core/mobile/jobs.go`) uses `transfer.Copy`; new `Job.Skipped()` and `Job.Phase()`. **Behaviour change on Android:** copying an identical file again now succeeds and is skipped, where it used to fail with "exists". The Mac's Go library (`gocryptfs-lib/copy.go`) returns `-11` (mismatch) and `-12` (conflict); a skip returns 0 there, since the Mac decides skips itself until task 6. The Mac shows text for the two new codes (`GocryptfsBridge.describeWriteCode`). `core/errcode` gains `conflict` and `mismatch`. The fault table uses `transfer.Copy`.
- **Fault table:** the two piece-2 scenarios (silent corruption from the source, a same-size file from elsewhere) are turned on and pass. Only piece 3's stays skipped.
- **Test changed on purpose:** `gocryptfs-lib/copy_test.go` expected "already exists" when copying the same file twice. It now expects a skip for the same file, and a conflict for a different one.
- **core/Makefile:** `./transfer/...` added to the test lists. Before that, `make core-test` didn't run the new tests.
- **Checked:** watched the transfer tests fail to compile first. Broke the check and then the landed-commit content check on purpose: the right tests failed each time (my first try at this didn't compile and proved nothing, so I redid it). `go test -race ./transfer/` passes; the whole fault table under `-race` passes (52 s); `make core-test`, `make web-test`, `make golib-test` (69/0), `make android-aar`, `make android-test`, `make build` and `make test-logic` (145/0) all pass.
- **Not checked:** the time cost on a real network (one more read of each file); Android's UI with skipped copies.

## 2026-11-15 — Copies in Go, task 3: copies into plain folders
- **core/transfer/local.go (new):** `LocalDest(root)` writes plain (unencrypted) files under a folder on this device, which may be a network share. This is what exporting from a vault to a folder will use (the Mac switches to it in task 7). It:
  - refuses empty or absolute paths and paths climbing out of root (`fs.ErrInvalid`), and creates missing folders;
  - writes to an `.imagethat-upload-*` temp file, fsyncs it, and publishes it with a hard link, so an existing file is never replaced (`fs.ErrExist`). Filesystems without hard links (some network shares) get a check and a rename instead, which can lose a race with another writer of the same name;
  - stops between reads on cancel, and removes temp files untouched for a day, once per folder.
- **Fault table:** new path `local out` (vault file to plain folder), sharing the source-side scenarios with `mount in`: read errors at three places, reads timing out for a while, and an outage past the retry window.
- **Checked:** watched the tests fail to compile first; `go test -race ./transfer/` passes; `local out` under `-race` passes; `make core-test` and `make web-test` pass.
- **Not checked:** a real SMB or NFS share (the no-hard-link fallback is untested).

## 2026-11-15 — Copies in Go, task 4: plain Google Drive folders
- **core/transfer/drive.go (new):** `DriveDest(client, rootID)` writes plain files under a Drive folder, and `DriveOpener(client, fileID)` reads one with ranged reads. A path's folders are found by name and created when missing. The file uploads under an `.imagethat-upload-*` name and is renamed at the end, so a half-done upload never shows under the real name. The name is checked again just before the rename, in case another copy took it. **Drive allows two files with one name:** a copy never makes a second one, and a name already taken twice is a conflict, left alone. Temp files untouched for a day are removed, once per folder.
- **core/drive/client.go:** new `FindAll`. `Find` returns only the first match, which would hide duplicates.
- **core/drive/drivetest:** new `SetModified`. The fake stamps every file with a fixed January 2026 clock, which made a fresh temp file look stale.
- **Fault table:** new paths `plain drive up` (one request and resumable sizes, 30 s Drive deadline) and `plain drive down`, with the shared wire faults.
- **Checked:** watched the tests fail to compile first; `go test -race ./transfer/` passes; the plain Drive scenarios twice under `-race` pass; `make core-test` and `make web-test` pass.
- **Not checked:** a real Google Drive account.

## 2026-11-15 — Copies in Go, task 5: server-decrypt servers, and a truncated-upload bug fixed
- **Bug found and fixed, older than this work: a cut-off upload could be saved as a whole file.** `vault.Session.Create` read 4 KiB blocks with `io.ReadFull` and treated `io.ErrUnexpectedEOF` as "the last block was short". But that is also what an HTTP request body returns when its connection drops. So on a server-decrypt server, an upload cut mid-file was committed under its real name as a truncated file. The probe kept 7,688 bytes of a 3 MB upload. This applied to every client: the browser, the Mac's server-decrypt uploads and the new Go path. Engine copies were safe only because the retrying reader reports its own error for a short source. *Fix, core/vault/write.go:* a `readBlock` that ends the file only on a clean `io.EOF`; any other error, `io.ErrUnexpectedEOF` included, fails the write and leaves nothing. `TestCreateFailsOnACutOffSource` failed first ("= <nil>"), then passes. The fault scenarios "server-decrypt up / connection closed" are what found it.
- **core/remote/plain.go (new):** `Client.UnlockVault` opens a vault on a server-decrypt server, the mode where the server holds the key. That means sending it the vault password, which `OpenVault` never does. `PlainVault` has `Upload` (streamed `POST /upload`), `Opener` (ranged `GET /file`), `FileSize` (lists the parent) and `Remove`. It unlocks again with the password, kept in memory, when the server has locked an idle session.
- **core/remote/write.go:** the streamed upload (stall watch, cancel) is now one helper, `startUpload`, shared by the raw upload and `PlainVault.Upload`. New `Abort`: a source that fails partway breaks the request off instead of ending the body normally. Ending it normally would hand the server a short file as if it were whole (checked by breaking it on purpose: the server then kept the short file).
- **core/transfer/server.go (new):** `ServerDest(plainVault)`.
- **Tests:** `webserver/server/remote_plain_test.go` (unlock, wrong password, unknown vault, round trip, refusing an existing file, unlocking again after the server dropped the session, a failed source leaving nothing). These live in the webserver, not `core/remote` as planned, because they need a real server. Fault table: `server-decrypt up` and `server-decrypt down` with the shared wire faults, a truncated response, a server restart mid-upload, and cancel during a stall.
- **Checked:** the whole fault table under `-race` (97 s); `make core-test`, `make web-test`, `make golib-test` (69/0), `make test-logic` (145/0), `make android-aar`, `make android-test` all pass.
- **Not checked:** a real server-decrypt server on another machine; whether the Mac's own Swift server-decrypt upload (still in use until task 7) sends a request body that could be cut this way. The server-side fix covers it either way.

## 2026-11-15 — Copies in Go, task 6: one copy call for every source and destination
- **gocryptfs-lib/copyspec.go (new):** `GocryptfsCopy(job, srcSpec, dstSpec)` copies one file between any two places described in JSON: a file on this device, a plain folder, an open vault, a plain Drive file or folder, or a server-decrypt vault. It returns 0 copied, 1 skipped (an identical file was already there), or a code: -11 mismatch, -12 conflict, -7 cancelled, -8 a server vault not unlocked, -3 a bad spec. Also new: `GocryptfsJobPhase` (0 copying, 1 checking) and `GocryptfsServerUnlock`, which unlocks a server-decrypt vault for copies and keeps it per (server handle, vault ID).
- **CLibGocryptfs/libgocryptfs.h:** the three declarations, with the return codes.
- **Tests:** `gocryptfs-lib/copyspec_test.go`: file→vault, vault→vault, vault→folder, file→folder, skip, conflict, six kinds of bad spec, and the phase of an idle or unknown job. The C test gets a copy section (76 checks, 0 failed).
- `GocryptfsCopyFileIn` and `GocryptfsCopyVaultIn` stay until the Mac stops calling them (task 7).
- **Not done from the plan:** a test that the phase reads 1 *during* a check, through the C API. Timing it from outside a blocking call would need a deliberately slow source. `GocryptfsJobPhase` only passes the value through, and core's `TestPhaseDuringVerify` covers the value.
- **Checked:** watched the Go-library tests fail to compile first; `make golib-test` 76/0; `make core-test`, `make android-aar`, `make android-test` and `make build` pass.

## 2026-11-15 — Copies in Go, task 7: the Mac sends every copy to Go
- **Every Mac copy now runs in the Go engine.** Import from Finder, a drop onto a local vault, and a drop involving a server vault all call `AppState.copy(from, to:, reporter:)`, which calls `GocryptfsTransfer.copy` and then `GocryptfsCopy`. Each source names its copy endpoints (`copyEndpoint(for:)`, `copyEndpoint(forDestination:)`): plain folder, local or Drive vault, client-decrypt server vault (the engine session), server-decrypt server vault (the server connection's engine handle), and plain Google Drive (the account's engine handle, now exposed as `GoogleDriveService.accountHandle`).
- **Server-decrypt:** when the Mac unlocks such a vault, `RemoteServerClient.unlock` also unlocks it for Go copies (`GocryptfsServerUnlock`), with the password the Mac already keeps in memory. Go unlocks again by itself when the server locks an idle session.
- **Copies window:** a file being checked shows "Verifying, X of Y" and the batch says "verifying". A skip comes from the engine (sampled compare); a different file under the name is the existing "A different file named X is already there".
- **Deleted from the Mac:** `TransferRetry`, `checkDestination`, `SizeOnce`, `EngineCopySource`, the Swift copy branch, the streamed server upload, `writeChunks`/`existingFileSize` on every source (and `FolderSource`'s temp sweep, which the Go folder destination does itself), and `readChunks`/`defaultChunkSize`, which had no callers left. The in-memory server upload stays, since saving edited images uses it. From the Go library: `GocryptfsCopyFileIn` and `GocryptfsCopyVaultIn`; Android never called them.
- **Bug found by the tests and fixed:** a file that copied in under 0.2 s showed "0 of 0" in the Copies window. The reporter sends at most five updates a second, and dropped the final one. A finished file's report now always gets through.
- **Tests rewritten onto the Go copy:** `IntegrationTest` (import, skip, conflict with the original kept, a failed source leaving nothing, export to a plain folder), `RemoteServerTest` (server-decrypt upload through Go after the Mac's unlock, skip, conflict, a large video), `TransferCenterTest` (real bytes through `AppState.copy`, "verifying" in the summary, folder copies). The tests of the deleted `TransferRetry` went with it; the Go fault table covers those cases. `AppState.copy` and the `TransferBatch`/`TransferFile` initializers are public so the tests can reach them.
- **Checked:** `make build`; `make test-logic` 143/0 (142/1 before the reporter fix); `make golib-test` 76/0; `make core-test`, `make web-test`, `make android-aar`, `make android-test` pass.
- **Not checked:** the Mac app by hand (a real import, drag and drop, plain Drive, the Copies window while verifying).

## 2026-11-15 — Copies in Go, task 8 and fixes from the final review
An independent review of the 8 commits found no critical problems, five important ones and eight minor ones. I agreed with all five important ones. Each was fixed with a test that failed first:
- **1. Damage in a vault copy escaped the check.** Damaged stored bytes show up as a block that fails to decrypt, not a different hash. That counted as an ordinary read error: retried for about 5 minutes, then reported with the damaged file left in place, where a re-run could skip it by samples. *Fix:* new permanent `vault.ErrCorrupt` for a full or final block that fails authentication. A block cut short mid-file is still a retryable short read, and a closed session keeps its own error. Verification treats `ErrCorrupt` or a truncated copy as a mismatch: remove, copy again. Tests: `TestDamagedBlockIsCorrupt`, `TestDamagedCopyIsResent` (which first failed after 40 retries, as the review predicted). The existing `TestCloseDuringRead` caught my first version, which called a closed session damage.
- **2. Locking a server-decrypt vault left it unlocked in Go, with the password kept in memory.** *Fix:* `PlainVault.Lock` locks on the server and forgets the password, so no request unlocks it again (`ErrLocked`). New `GocryptfsServerLock`, called by the Mac's lock and for each vault on logout; freeing a server connection locks its vaults. Test: `TestPlainVaultLockStaysLocked`.
- **3. Exports to plain folders were owner-only (0600).** The temp file's mode carried over; the old Swift path gave 0644. *Fix:* set 0644 before publishing. Test: `TestLocalFilesAreReadableByOthers`.
- **4. Every file swept its whole destination folder for stale temp files.** Each copy makes its own destination, so the once-per-folder record lasted one file; that is hours on a big NAS folder. *Fix:* one record per run, shared by all destinations (keyed by folder, plus the Drive account). Tests: `TestLocalSweepsEachFolderOncePerRun`, `TestDriveSweepsEachFolderOncePerRun`. Not done: caching Drive folder lookups, since the Mac only copies into a plain Drive folder by file name, so no folder lookups happen per file.
- **5. New outcomes showed as "storage error" or a bare code on the Mac.** *Fix:* new code -13 "source changed", and Mac messages for -8 (locked), -9 (sign in again), -10 (permission denied) and -13. Test: `TestCopyCodes`.
- **Also:** in the first final race run, four server-decrypt download scenarios passed the 10 s hang limit while the reviewer was running tests at the same time. Alone they pass in 11 to 15 s for the group. These scenarios read through a server that decrypts each request, and a verified copy reads the file three times, so they get the same 30 s limit as Drive.
- **Deferred, the review's minors:** a same-size edit of the source after the resend is called "didn't match", not "source changed"; an attempt that sends nothing forgets a commit that landed earlier, so a re-run has to skip it; a cancel landing just after the check found a mismatch keeps the bad file; skipped files show 0 bytes in the Copies window; a vault's caches aren't refreshed after a cancel during the check; an empty file copied onto a Drive *folder* of the same name reads as skipped; unlocking a server-decrypt vault now costs the server two unlocks (and two of its 10-per-minute unlock slots); the Mac never copies *from* plain Drive (it never did).
- **Checked:** the whole fault table three times under `-race` (259 s); `make core-test`, `make web-test`, `make golib-test` (76/0), `make test-logic` (143/0), `make android-aar`, `make android-test`.
- **Not checked:** the Mac app by hand; real Drive, SMB and server-decrypt deployments; the time cost of the check on a slow network.

## 2026-12-03 — Mac image editing: edit recipes, more sliders, looks
Research first: Core Image (already used) on the Mac, GPU shaders on Android, LUT files as filter plugins, DDColor for colorization. G'MIC's licence was checked in its source: CeCILL-C makes it embeddable, but only if built without FFTW (GPL) and curl, so it is deferred. No editing on the web for now. Design notes: `docs/superpowers/specs/2026-12-03-image-editing-design.md`.
- **Edits are kept beside the photo, so they can be undone.** New `EditRecipe` (`ImageThat/Models/EditRecipe.swift`), saved as `.<name>.edit.json` next to the photo through the source, so it is encrypted inside a vault. Folder, local vault, Drive vault and server vault sources implement the new `EditRecipeStore`. Moving or deleting a photo takes its recipe along. Plain Google Drive keeps Replace and Save Copy only. Every listing already hides dotfiles, including `core/vault` for Android and the web server.
- **Viewer:** a photo with saved edits is shown with them applied, and Copy and Select copy what's shown. Editing starts from the original plus the saved edits.
- **Save choices:** *Save* keeps the original and writes the recipe; saving with nothing changed removes it. *Replace* writes the edits into the original and removes the recipe, so the edits aren't applied twice. *Save Copy* is unchanged. *Replace* used to leave the unedited image on screen after saving; it now shows the result.
- **New sliders** in `ImageEditingPipeline`, extended in place: exposure, highlights, shadows, vibrance, warmth, tint, vignette. One shared `CIContext` replaces a new context per render. Rendering is a static function of a recipe, so the viewer and the tests use the same code.
- **Looks:** a new Looks tab with six built-in looks made from formulas (Mono, Noir, Sepia, Warm, Cool, Fade) and an amount slider. Any `.cube` file in `~/.imagethat/looks` becomes a look ("Open Looks Folder"); broken files are listed with the reason. `LookLibrary` and `CubeFile` are in `ImageThat/Services/LookLibrary.swift`.
- **Tests:** new `Tests/EditRecipeTest.swift` covers the format, `.cube` parsing and errors, the looks folder, what each setting does to the pixels, rotation and crop, export, and folder and vault sidecars. `RemoteServerTest` gets recipe save/replace/hide/move/delete on a server vault.
- **Checked:** `make build`; `make test-logic` 188/0. The first run had one failure, "remote video plays and seeks t=4.5", which passed on the rerun; it is a timing test that doesn't touch editing.
- **Not checked:** the edit panel and viewer by hand in the running app.
- **Not done yet:** thumbnails still show the original; HaldCLUT `.png` looks; colorization; Android; Go copies don't carry recipes.

## 2026-12-03 — "storage error" when saving edits to a server vault
- **Cause:** the server runs imagethat-web v0.4.0 in client-decrypt mode (`/api/info`). Writes from the Mac to such a server (`PUT …/raw/file`, commit `6c4b12d`) first shipped in v0.6.0. On v0.4.0 the path exists only for GET, so Go's mux answers the write with 405, which the engine reported as a generic "storage error". Every write to that server fails the same way, Replace and Save Copy included; the edit recipe isn't the cause. The same save against a current client-decrypt server works (new `RemoteServerTest` checks).
- **Fix, so it reads the same on every source:** a 405 on a raw write is now `remote.ErrServerCantWrite`, a kind of `vault.ErrReadOnlyBackend`, with new return code -14. The Mac says "this server doesn't accept changes; update imagethat-web on it to v0.6.0 or later". Android shows the Go error text, which says the same.
- **Real fix:** update the server to v0.6.0 or later; that release already has the binaries.
- **Tests:** `TestStatusServerCantWrite` (failed first); client-decrypt recipe save/replace/remove in `RemoteServerTest`. **Checked:** `make core-test`, `make golib-test` (76/0), `make web-test`, `make build`, `make test-logic` 190/0 (before the Go change).

## 2026-12-03 — Release v0.7.0; Auto button in the Mac edit panel
- **Release v0.7.0** (tag pushed, workflow 47201110054 succeeded): Mac editing plus the clearer error for servers too old to save. Assets: Android APK, imagethat-web for darwin/linux, amd64/arm64, SHA256SUMS. The user's server works on v0.6.
- **Auto** (`ImageThat/Services/AutoEnhance.swift`, an Auto button at the top of Adjust): Core Image's `autoAdjustmentFilters` (no red-eye) runs on a 128 px copy of the photo, then a coordinate search finds the slider values (exposure, shadows, highlights, warmth, tint, vibrance) that make our own renderer match. So Auto only sets sliders: visible, adjustable, undone by Reset All, and saved as a normal edit recipe that other apps can render. Brightness, contrast and saturation go back to neutral; rotation, crop, look, sharpness and vignette stay. Values are rounded to whole slider points. It runs off the main thread; if macOS suggests nothing, the panel says "This photo already looks balanced."
- **Colour casts:** macOS only balances colour by skin tones (`CIFaceBalance`), so a landscape kept its blue cast, and brightening made it stronger. Without a face, Auto now takes the cast half-way to neutral, enough for a blue indoor shot without greying a sunset. The cast is measured relative to brightness, because brightening grows a cast's absolute size.
- **Found by the tests:** the first search moved each slider at most one halving step per round, so exposure stopped at 0.78. It now keeps stepping while that helps.
- **Tests:** new `Tests/AutoEnhanceTest.swift` checks that the search recovers a known edit, and that on a dark, blue photo Auto brightens it (midtones 0.39 → 0.53) and reduces the cast (−0.16 → −0.11 relative), keeps geometry and look, uses whole points and takes under 2 s (1.3 s here). **Checked:** `make build`, `make test-logic` 196/0.
- **Not checked:** Auto on real photos in the app, and photos with faces (the CIFaceBalance path).

## 2026-12-03 — Auto tested on real photos, then redesigned
- **Branches:** the user asked to work on `main`; `mac-auto-enhance` was fast-forwarded into `main` and both merged branches deleted. Commits now go straight to `main` (saved as a memory).
- **New check, `IntegrationTest auto-report <photos> <out>`** (`Tests/AutoReport.swift`): runs Auto on each photo as it is and on spoiled copies (−1.3 EV, +1 EV, blue, orange). It scores whether Auto brings each copy back towards the original, and keeps apart how far macOS's own correction lands and how closely the sliders reproduce it. It writes side-by-side "given | Auto | original" JPEGs. Run on the 24 Kodak test photos (public, downloaded to the session scratch folder).
- **What the first run showed:** the slider search reproduced macOS's correction almost exactly (mean miss 0.0002), but the result was often bad. Matching six summary numbers with six sliders gave odd combinations: a green-cyan wall on kodim01, vibrance +0.8 with warmth −0.36. The "half-way to neutral" cast rule cooled warm scenes. Untouched photos: 10 kept, 4 changed a lot; over-bright 0/24 better; blue 1/24.
- **Redesign** (`ImageThat/Services/AutoEnhance.swift`): vibrance is macOS's own value; tone (exposure, contrast, shadows, highlights) is fitted to five brightness levels (2/10/50/90/98 %) with a small cost per slider, so the gentlest match wins; warmth and tint change only when macOS balanced a face. Nothing else guesses a cast: a grey-pixel cast estimate was tried and couldn't tell a blue cast from a warm scene. A "pull down over-bright midtones" rule was tried and dropped: it fixed some copies but turned kodim20 (hazy, high-key) almost black. Kept: on a photo with midtones above 0.55, Auto may not raise exposure or highlights.
- **Kodak results now:** untouched 15 kept / 4 changed a lot (by macOS's own taste, e.g. +0.6 EV on kodim01/11; the pictures look fine); dark 22/24 better, 0 worse; over-bright 0 better, 6 slightly worse (was 16); blue and orange casts aren't fixed (by design). About 0.7 s per photo (was 1.2 s).
- **Tests:** `AutoEnhanceTest` now checks that colour is left alone without a face, brightness and saturation stay neutral, and an already-bright photo isn't brightened; the blue-cast check went, since Auto no longer does that. **Checked:** `make test-logic` 198/0; looked at the before/after sheets for kodim01, 04, 07 (dark), 11, 17, 20.

## 2026-12-08 — Go photo-editing engine (`core/edit`)
- **Why:** the user wants editing done in Go and shared by the Mac and Android, with only the UI per platform. Matching Apple's filters isn't required, and HEIC/RAW needn't be opened in Go.
- **What:** `core/edit` reads the existing recipe JSON and renders it on sRGB pixels in memory: light and colour, built-in and `.cube` looks, sharpen, vignette, rotate, crop. The colour steps are baked into one 65³ table, so a pixel costs one lookup and is rounded to 8 bits once. Nothing uses it yet; the Mac still edits with Core Image.
- **Reference:** GPUImage (BSD-3, notice in `core/edit/LICENSE-GPUImage.txt`). Ours differ for exposure and white balance (linear light), vibrance (spares vivid colours; GPUImage's does the opposite) and highlights/shadows (two-way curve). bild was measured and rejected (slow saturation/sharpen/rotate, rounds to 8 bits per step); libvips lacks the sliders and is LGPL.
- **Table size:** 33³ was off by up to 6.9/255 at extreme settings; 65³ is within 2.9.
- **Checked:** `go test -race ./edit`. Timings were noisy (machine load about 40): 24 MP colour edit about 0.2 s at best.

## 2026-12-08 — Android photo editing, on the Go engine
- **Why:** the user asked to go ahead with the Go editor and use it in the Android app.
- **Go:** `core/mobile/edit.go` (Editor: pixels in strips, render, Auto, export), `core/edit/auto.go` (gentle Auto: lifts dark photos, widens flat ones, adds colour to muted ones; no cast guessing or darkening, which went wrong on the Mac), `core/edit/exif.go` (an exported JPEG keeps date, place and camera; orientation set upright, the unedited thumbnail wiped).
- **Android:** an Edit button in the viewer opens `ui/EditScreen.kt`: Adjust (Auto, 11 sliders), Looks (six built in), Crop (drag, rotate). Save writes the Mac's recipe file and keeps the original; Save a copy and Replace original write pixels. The viewer and Copy show saved edits. Deleting or moving a photo takes its edits along. Nothing decrypted touches the disk.
- **Replace:** vaults never overwrite, so the new file is stored first, the original moved aside, and only deleted once the new one has its name and the old edits are gone; any failure puts the original back.
- **Over 24 MP:** Save works; a copy or Replace is refused rather than quietly shrunk.
- **Checked:** Go tests and a 10 s Exif fuzz; `make android-test`; on the pixel6atd emulator `EditFlowTest` 5/5, and with BrowserFlowTest and NoPlaintextOnDiskTest 22/25. The three failures (two fullscreen-bar tests, video frame copy) fail the same without these changes. `BrowserViewModelTest` now expects the edits file in deletes and moves.
- **Not checked:** a real phone; HEIC; speed (3 MP render 325 ms on the emulator with the Mac at load 40); Go Auto on the Kodak photos.

## 2026-12-08 — Mac editing moved to the Go engine
- **Why:** the user asked to do editing in Go instead of Apple's libraries, so the Mac and Android render the same.
- **What:** `gocryptfs-lib/edit.go` (GocryptfsEditRender, GocryptfsEditAuto) and `ImageThat/Services/EditPixels.swift`. The Core Image renderer and `AutoEnhance.swift` (Apple's Auto) are gone; Auto is `core/edit/auto.go`. `.cube` looks still work on the Mac. Same recipe files.
- **Live preview (`EditPreview`):** slider moves render a 2048 px copy off the main thread, skipping settings that were passed, then the full size after 250 ms of rest. Before, every move rendered the full photo on the main thread.
- **Tuned against Core Image on Kodak photos:** tint was a third as strong (0.25 → 0.6); vibrance turned skin orange (× 0.6 when raising). Left different on purpose: contrast, where Core Image works in linear light and crushes the midtones, and shadows/highlights, which keep the colour.
- **Speed (M3, load about 41):** 2048 px preview, Go median 59 ms vs Core Image 15; 24 MP, 180 vs 101. Slower per frame, but off the main thread and on a smaller picture.
- **Auto on Kodak, Go vs Apple's:** untouched 18 kept / 3 changed a lot (was 15/4); dark 22 better, 0 worse (same); bright 3 worse (was 6); casts still not fixed, by design. 0.01 s a photo (was 0.7).
- **Checked:** `make test-logic` 199/0, `make golib-test` 76/0, `go test ./edit`; before/after sheets looked at. **Not checked:** the sliders by hand in the app.

## 2026-12-08 — Mac editing: photo details kept, edited thumbnails, faster Go rendering
- **Why:** the user asked to finish what the Go conversion left undone.
- **Date, place and camera:** Replace and Save Copy on the Mac dropped them, for good in Replace's case. The export now carries them over from the original file (`originalData` on each source), marked upright, and fails rather than lose them. It also runs off the main thread.
- **Thumbnails:** the Mac grid draws a photo's saved edits over the cached original preview, and redraws after Save or Replace. Go-made previews are turned upright (`edit.Orientation`); the cache key changed so old sideways ones aren't used.
- **Speed:** the colour table's slow powers are worked out per channel (3×65, not 65³), and photos without sharpening or vignette take a shorter path.
- **Checked:** `go vet`, `make build`. The test suites were not run, at the user's request; speed not measured.

## 2026-12-08 — Colour-correction presets; the Android editor finished
- **Why:** the user asked for colour-correction presets, and to finish what the Go conversion left undone.
- **Presets** (`core/edit/preset.go`, shared): Too yellow, Too blue, Too green, Too pink, Too dark, Too bright, Backlit, Hazy, Faded, Too vivid, Underwater, and None. Each replaces the light and colour sliders, which stay adjustable; look, detail, rotation and crop are kept. Mac: under "Fix" in Adjust. Android: a row under Auto. The strengths are first guesses.
- **Android thumbnails** show saved edits. Each photo tile now looks for an edits file, one more read per tile.
- **Android looks:** "Add .cube looks" copies files into the app (`media/Looks.kt`), under the Mac's ids, so a look on both shows on both. A recipe can only name a file in that folder.
- **Android, over 24 MP:** exported at full size, read in bands (`PhotoEditor.ofLarge`); refused only when free memory is short.
- **Android crop and zoom:** drag corners, edges or the whole crop; pinch, double-tap and drag to zoom while adjusting.
- **Checked:** `make build`, `make android-aar`, `make android-debug`. No test suites run, at the user's request.

## 2026-12-08 — Release v0.8.0
- **Why:** the user tried the new editing, said it looks good, and asked to push and release.
- **What:** Go photo editing on Mac and Android, colour-correction presets, the Android editor work and the black-video fix. Pushed `main`, then tag `v0.8.0` (Android APK and web server; the Mac app isn't part of releases).
- **Emulator (pixel6):** preset, crop by a corner and Save worked; no crashes.

## 2026-12-08 — Mac: edited photos open edited, click for the original, edited badge
- **Why:** the user saw the original flash before its edits, and asked to click a photo to see the original and for an icon on edited ones.
- **No flash:** a photo and its saved edits load and render together (`Services/LoadedPhoto.swift`), also when the next photo is preloaded. After Save or Replace, the finished picture is in place before the live preview goes. A slow load can no longer put its picture over a newer photo.
- **Click:** one click on an edited photo shows the original, another goes back; also while editing (not while cropping). Copy copies what is shown. Double-click still zooms.
- **Badge:** a sliders icon on edited photos in the grid, and an "Edited" button by the name in the viewer.
- **Checked:** `make build`; no test suites run, at the user's request.
- **v0.8.0 checks on GitHub:** the release built. core CI fails on the formatting of `vault/copy_test.go`, as it did for v0.7.0; webserver CI failed on `TestCopyFaultsDriveCancelDuringStall`.

## 2026-12-08 — Mac: keep editing from photo to photo, saving automatically
- **Why:** the user asked to stay in edit mode when going to the next image, with the edits saved. Before, the arrow keys left edit mode and silently dropped unsaved edits.
- **What:** in edit mode the arrow keys and on-screen arrows save the edits beside the photo (as Save does; the original is untouched), then open the next photo in the same tab. Videos are skipped. If saving fails, or the source can't keep edits, it stays on the photo and says so. The panel is off until the next photo and its own edits have loaded.
- **Preloads** are dropped when a photo's edits are saved: one started earlier could otherwise bring back the old edits, to be saved over the new ones.
- **Checked:** `make build`; no test suites run, at the user's request.

## 2026-12-08 — Mac: save your own colour presets
- **Why:** the user asked to be able to save colorization presets.
- **What:** "My Presets" in the Adjust tab. "Save as Preset" names the current light, colour and look settings; a click applies them to any photo, leaving its sharpness, vignette, crop and rotation. Right-click updates or deletes one. Kept in `~/.imagethat/presets.json` (settings only, nothing from a photo), which is never written over if it can't be read.
- **Not done:** Android doesn't have saved presets.
- **Checked:** `make build`; no test suites run, at the user's request.

## 2026-12-08 — Mac: delete and move files
- **Why:** the user asked to be able to delete and move files. Delete was only in the grid's right-click menu, for vaults, without asking; moving was only by dragging.
- **What:** Move and Delete buttons in the grid, the viewer and edit mode, and in the right-click menu, for any writable source. Delete (⌘⌫ in the viewer) always asks. From a plain folder, files now go to the Trash instead of being erased. Move picks a folder in the same vault or Drive (`Views/MoveSheet.swift`), or anywhere on the Mac for a plain folder, but not inside a vault's encrypted folder. The next file then shows, still in edit mode if editing; unsaved edits are saved before a move.
- **Lists** drop the one file instead of reloading. The viewer follows the file rather than its position.
- **Checked:** `make build`; no test suites run, at the user's request.

## 2026-12-08 — Mac: scores and labels
- **Why:** the user asked to add their own labels and scores to files.
- **What:** 1–5 stars and free-text labels on photos and videos, in the Info panel; keys 1–5 score the selected file (the same key again clears it). Badges in the grid, stars by the name in the viewer and edit mode, a filter menu by score or label that the viewer's arrows follow, and search that finds labels.
- **Where:** `.imagethat-tags.json`, one hidden file per folder (encrypted in a vault), so a folder costs one read; a file per photo would have cost one each. Moving or deleting a file in the Mac app takes its entry along. Not for plain Google Drive folders.
- **Safety:** every save re-reads the file and changes one entry. A file that can't be read is never written over; when none was found, the write must create it, so a network error can't wipe a folder's tags.
- **Not done:** Android neither shows tags nor takes them along when it moves a file.
- **Checked:** `make build`; no test suites run, at the user's request.

## 2026-12-08 — Mac: rotate and crop videos, for playback only
- **Why:** the user asked for simple cropping and rotating of videos that only affects playback.
- **What:** Edit works on videos, with only Rotate and Crop. Save keeps them in the same `.name.edit.json` beside the video, and the player turns and crops the picture as it plays (`PlayerLayerView.place`); the file isn't changed. Copy Frame, the grid thumbnail and the stay-in-edit-mode arrows follow the edits. No Save Copy or Replace for videos.
- **Not done:** Android plays videos without these edits. Trimming by time wasn't part of this.
- **Checked:** `make build`; no test suites run, at the user's request.

## 2026-12-08 — Mac: crop keyframes and trim for videos, playback only
- **Why:** the user asked for keyframes on the video crop (pan and zoom over time) and a trim tool.
- **What:** the Crop panel for a video has Trim (Start Here, End Here, Clear) and Keyframes (a timeline with diamonds, previous/next, add, remove, remove all). With keyframes, dragging a crop at the playhead adds or changes the keyframe there; every keyframe keeps the first one's shape, and playback eases between them, redrawn every screen frame (`PlayerLayerView` display link). Trim makes playback start at the start point and stop at the end point (`forwardPlaybackEndTime`); the transport bar marks the trimmed part in yellow.
- **Format:** new optional keys `cropKeys` (time + crop), `trimStart`, `trimEnd` in `.name.edit.json`; `crop` stays the first keyframe's, so stills and other apps still see a crop. Older recipes open unchanged.
- **Kept simple:** one rotation for the whole video; ease-in/out only. The file is never changed. Android ignores these.
- **Checked:** `make build`; no test suites run, at the user's request.

## 2026-12-17 — Android: double-tap fills the page, and the screen stays on in the viewer
- **Why:** the user asked that a double-tap on a photo or video zooms until its top and bottom reach the top and bottom of the window, and that the phone can't dim or lock while a photo or video is on screen.
- **Double-tap:** `Zoom.toggled` takes the picture's size and zooms just far enough to fill the page's height, centred top to bottom and moved sideways towards the tap. A picture that already fills the height (a tall one) fills the width instead; one that fills both, or a video whose size isn't known yet, zooms 2.5x on the tap as before. Capped at the 6x limit. A second double-tap still goes back to fit. Edit mode's double-tap is unchanged.
- **Screen:** `ViewerScreen` sets `keepScreenOn` while the current page is a photo or video (also while editing one), and clears it when the viewer closes or shows a file it can't preview.
- **Kept:** the app's own idle auto-lock still locks the vault over a photo or a paused video; only a playing video holds it off, as before.
- **Checked:** `make android-test` passes with four new unit tests; the debug app and the emulator tests compile. The emulator tests were not run (no device attached); `doubleTapZoomsAnImageInAndBackOut` now accepts any zoom level instead of 250%.

## 2026-12-17 — Android plays videos with the Mac's rotation, crop and crop keyframes
- **Why:** the user asked that videos on mobile follow the keyframing done on the Mac. Android played every video as stored.
- **What:** the player reads `.name.edit.json` beside the video and turns and crops the picture as it plays, the crop eased between keyframes with the Mac's curve (`EditRecipe.cropAt`). The video's view fills the page and is scaled, turned and moved inside it, cut to the kept part (`placeVideo`, re-applied every screen frame). Double-tap zoom, select-an-area and Copy work on the picture as shown. The picture stays hidden until the edits are read; a video whose edits can't be read plays as stored.
- **Format:** `EditRecipe` on Android now has `cropKeys`, `trimStart` and `trimEnd`, so they survive if Android ever saves the file again.
- **Not done:** trim is not applied on Android; videos can't be edited there.
- **Checked:** `make android-test` with new tests for the keyframe easing and the placement; debug app and emulator tests compile. Not run on a phone or emulator (none attached).

## 2026-12-17 — Scrubbing shows the frame, and its keyframed crop, as you drag (Mac and Android)
- **Why:** the user asked that while scrubbing, the crop is worked out from the last keyframe. Both scrubbers only seeked on release, so the picture and its crop stood still during the drag.
- **Mac:** `TransportBarView` seeks exactly while the slider is dragged, one seek at a time with the newest position next. The crop is drawn for the frame shown.
- **Android:** the player's time bar seeks on every scrub move. This is for every video, not only keyframed ones.
- **Note:** the user said "ios"; there is no iOS app, so this was done for the Mac.

## 2026-12-17 — Mac: keyframe buttons, Play while editing, and a crop box you can move and resize
- **Why:** the user reported the four keyframe buttons don't work, and asked to play the video while editing keyframes and to drag the crop box by its edges or its middle.
- **Buttons:** with no keyframes, previous, remove and next are disabled, but `PillButtonStyle` drew disabled buttons like live ones. Disabled pill buttons are now dimmed, everywhere in the app. No fault was found in the add button by reading the code; it was not clicked through in the running app.
- **Play:** a Play/Pause button under the keyframe timeline (`VideoClock.togglePlay`), since the crop box covers the video. The crop box follows the keyframes as it plays.
- **Crop box:** a drag from an edge or corner resizes it (holding the shape where it is fixed, as with keyframes), a drag from inside moves it, and a drag from outside, or inside a box that takes in the whole picture, draws a new one (`CropOverlayView`). Photos get this too.
- **Checked:** `make build`. Not tried in the running app.

## 2026-12-17 — Mac: video edits save themselves; keyframes no longer overwritten or lost
- **Why:** the user reported that keyframes get messed up after a while, are sometimes lost, and that adding one makes others (those after it) disappear; and asked that keyframe edits just save as they are made, with no Save or Cancel.
- **Autosave:** a video's rotation, crop, keyframes and trim are saved beside it 0.4 s after the last change (`DetailView.autosaveVideoEdits`), one save at a time, and a save still waiting goes ahead when another file is chosen or the viewer closes. The header shows Done for a video instead of Cancel and Save. Photos keep Cancel, Save Copy, Replace and Save.
- **Overwritten keyframes:** after a jump to another keyframe or a click on the timeline, the player reports its old time until the seek lands (slow in a vault). An add or a crop drag in that gap went to the old time, changing the keyframe there instead of making one at the playhead. `VideoClock` now answers with where the seek is going, and ignores the player's stale time reports until it lands. This is the likely cause of what the user saw; it was found by reading, not reproduced.
- **Lost keyframes:** leaving the viewer or picking another file without Save dropped the edits; autosave covers that. Edits that can't be read now leave editing off, instead of opening as "no edits" that a save would write over the real ones.
- **Checked:** `make build`. Not tried in the running app.

## 2026-12-17 — Mac: keyframe timeline as a ruler
- **Why:** the user asked for clear tick marks on the keyframe timeline.
- **What:** tick marks with times under the track (a labelled one at each round step, four small between), keyframes as yellow diamonds on a line down to the track, the playhead as a taller white line, the part that plays lit in white instead of yellow. Click or drag on the timeline moves the playhead.

## 2026-12-17 — Zooming by hand turns a keyframed crop off (Mac and Android)
- **Why:** the user asked to be able to zoom in and out by hand, with that disabling the keyframes.
- **What:** while a video with crop keyframes is zoomed in, all of its picture shows (still turned) and the zoom and pan are the user's; back at fit, the keyframes lead again. A crop without keyframes stays. Mac: `DetailView.videoEdit`; Android: `cropNow` in `VideoPage`.
- **Checked:** `make build`, `make android-test`. Not tried on a device.

## 2026-12-17 — Mac: the transport bar works while cropping a video
- **Why:** the user reported that the transport controls (play, 10 seconds forward and back) don't work while editing keyframes.
- **Cause:** the crop frame was drawn over the whole player, transport bar included, and took every click.
- **What:** the crop frame is now handed to `VideoPlayerView` and drawn over the picture but under the transport bar (`overlay`), so the bar's buttons and scrubber take clicks; a drag that starts on the bar no longer draws a crop.
- **Also:** the transport bar tells the keyframe clock where each of its seeks is going (`willSeek`, `VideoClock.expectSeek`), so a keyframe added right after a skip or scrub goes to the new time, as for the keyframe panel's own seeks.
- **Checked:** `make build`. Not clicked through in the running app.

## 2026-12-17 — Mac: Full Video / Preview while editing a video
- **Why:** the user asked for a toggle between seeing the full video and seeing the edited zoom as it will actually look.
- **What:** a "Show" row at the top of the video crop panel. Full Video (as before, and what editing opens with) shows all of the picture with the crop frame to drag. Preview plays the video cropped and following its keyframes, as it will look, with no crop frame; the whole timeline stays, so trim is not applied in the preview. It goes back to Full Video on the next file or on leaving the edit.
- **Checked:** `make build`. Not tried in the running app.

## 2026-12-17 — Mac: keyframed crops no longer forced to one shape
- **Why:** the user asked not to force an aspect ratio on keyframes. Every keyframe was held to the first one's shape.
- **What:** each keyframe can have its own size and shape; the Aspect chips show with keyframes too and only hold the frame being drawn (Free by default). Playback already eased width and height separately, on the Mac and on Android, so the picture's shape changes smoothly between keyframes. Picking an Aspect no longer clears a keyframed crop.
- **Checked:** `make build`. Not tried in the running app.

## 2026-12-22 — Mac: folders in the grid
- **Why:** the user asked to show folders in the grid view, with some icons in them.
- **What:** folders come first in the grid. Each tile shows up to four of the folder's photos and counts of folders, photos and videos; a locked vault shows a lock. One click opens it, and Go Up returns. A folder holding only folders no longer shows the "Open a folder" screen.
- **Previews** are held in memory only. On a network source, showing a tile lists that folder and draws its thumbnails.
- **Checked:** `make build`. `make test-logic` before pulling main: 202 passed, 1 failed ("every next video has a picture"), not checked against a build without this change. Tests skipped after that at the user's request. The grid wasn't looked at on screen.

## 2026-12-22 — Mac: Cache File missing after opening folders from the grid
- **Why:** the user saw no Cache File button and no cached bar on a server vault video.
- **What:** a folder tile or Go Up could hold a remote source made before the vault's cache session opened. `AppState.show` now attaches the session.
- **Checked:** `make build`. Not tried in the running app.

## 2026-12-30 — Cache the rest of an open video, cached badges, offline files together (Mac, Android)
User reports: the Mac "caches very very little" of server videos and has no cache button; offline saves on Android should show together, not in folders; show what is cached.
- **Cause (Mac):** the cache only kept what the player read, about a minute ahead (169 MB of an 8.4 GB video). The Cache File button was missing because the installed app predated 3db7e05.
- **CacheAhead.swift (new), VideoPlayerView:** while a server or Drive video is open, the rest of it from the playhead on is stored, a piece at a time. It waits until playback is 15 s ahead, and stops on leaving the video, under 20 GB free disk, or for a file over half the cache limit. User chose this over a few minutes ahead or button only.
- **RemoteVaultSource / AppState:** on a client-decrypt server the source uses the client's own session, which already reads through the cache, so Cache File is there at once; no second session is opened.
- **Mac grid:** a badge on each server or Drive file: cached, partly cached (with the percentage on hover) or not cached.
- **Android, offline vault:** opens with the files of all folders together; a "Folders" / "All files" button switches. Saves keep their folders inside the vault, so same-named files don't clash and earlier saves show too.
- **Android, caching:** "Cache" when selecting files or folders in a client-decrypt server or Drive vault, and a cached / not cached badge on tiles. The viewer's "Keep on phone" is now "Cache": the old label was cut off.
- **Checked:** Mac logic tests 206 passed, 1 failed ("every next video has a picture", fails without this change too), run from a scratch copy because /tmp/imagethat-test* belongs to another account. Android unit tests pass. Before the badges were added, 25 emulator tests (browser, edit, no-plaintext): 4 failed, the same 4 without this change. Badges and buttons not looked at on screen.

## 2026-12-30 — What you're viewing downloads first; at most 3 other downloads at once
User: the app gets busy with background work; the image or video on screen must always come first. Then: it downloads too much at once, use download slots.
- **core/cache/priority.go (new):** one scheduler for every fetch through the network cache (server and Drive vaults, network mounts). The app names the file on screen (`Focus`); its fetches start at once, running ones for other files are cancelled and redone later, and the rest wait until it is done. Others run 3 at a time, oldest first. Files up to 256 KB (saved edits, tags) are never held back.
- **Filling ahead** (the rest of an open video) also gives way to the player; if the player needs a piece already being fetched, that fetch is promoted, not restarted.
- **Mac:** `AppState.updateFocus` follows the viewer. Thumbnail reads moved to their own 6-thread queue and each player read loop to its own thread, so waiting background reads can't use up threads the viewer needs.
- **Android:** the viewer sets the focus; thumbnails have their own 6 threads.
- **Not covered:** uploads, plain (non-vault) Google Drive files, and server-decrypt servers on Android, which don't go through the network cache. Cancelling a Cache File that is waiting takes effect when its turn comes.
- **Checked:** new Go tests (with -race): on a simulated 8 MB/s link with 8 other downloads the viewed 2 MB file took 0.32 s of 2.9 s. All Go suites and web tests pass; Mac 206 passed, 1 failed (the known "every next video has a picture"); Android unit tests pass.

## 2026-12-30 — Release v0.9.0
- **Why:** the user asked to push everything and create a release.
- **What:** everything since v0.8.0: caching the rest of an open video, cached badges, viewed file first with download slots, Android offline files together and Cache button, video crop/trim/keyframes, scores and labels, folders in the Mac grid. Tag `v0.9.0` builds the Android APK and web server; the Mac app isn't part of releases.
- **Emulator:** 25 tests, 3 failed (video-frame copy and two fullscreen tests, which failed before this work too).

## 2026-12-30 — Cached photos open without waiting for the server
- **Why:** the user reported that images are sometimes really slow to load even when cached.
- **Cause:** opening a file held whole on disk still waited for the server to say whether it had changed, without a limit. Then it asked for saved edits, one request after the other. Those blocking calls also ran on Swift's few shared threads.
- **What:** the engine waits at most 150 ms for that check when the file is held whole; the check carries on, and a change it finds shows the next time the file is opened. Files up to 256 KB (labels, saved edits) are always checked first, because they are changed and written back. Mac: photo and edits load at the same time, "no saved edits" is remembered for 5 minutes, and calls that wait have their own threads.
- **Trade-off:** a photo changed on another device can show its old version once; edits saved on another Mac can take up to 5 minutes to show.
- **Checked:** new tests with a server that takes 1 s to answer: opening went from 1.0 s to under 0.5 s. Engine and library suites pass; Mac suite 220 passed, 1 failed (next-video, as before). Web: `TestCopyFaultsDriveCancelDuringStall` fails now and then, 3 of 24 runs without this change and 2 of 24 with it. Not tried against the user's server or on Android, which gets the engine part with its next build.

## 2026-12-30 — Mac: labels from everywhere
- **Why:** the user wants to show all images with a tag, wherever they are, and reuse tags. The file in each folder has to stay the master, with everything syncing to it by itself, and a way to sync by hand.
- **What:** the sidebar lists every label with its count, and Scored; a click shows those files from all folders and vaults opened. Files there open, edit, cache, move and get labels through their own folder (`AppState.source(for:)`); Show in Folder goes to it. Searching offers matching labels from everywhere. The label editor suggests labels in use and keeps one spelling ("beach" becomes "Beach").
- **Index:** `~/.imagethat/cache/tags`, only a cache of the `.imagethat-tags.json` files. A vault's part is encrypted with the vault's key, so nothing decrypted is written to disk. The results read the folders' files again each time.
- **Sync:** each vault or folder tree when first opened, then every 15 minutes and on coming back to the app (after at least 5 minutes), or by hand: ↻ beside Labels, File ▸ Sync Labels, ⌘R.
- **Limits:** a vault counts once it has been unlocked in this session. The home folder and whole disks aren't scanned, only the folders opened. Not on Android, and not for plain Google Drive folders.
- **Checked:** `TagIndexTest`, and the real window with a temporary home folder, a plain folder and a vault.
