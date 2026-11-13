# X5 Camera Control Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Control the Insta360 X5 (shutter, status, settings, live preview) from the Mac app and the Android app, with all camera logic in one shared Go package.

**Architecture:** `core/camera/insta360` holds the Bluetooth protocol, the OSC client, and a controller that routes each control. Each app supplies a thin Bluetooth link (CoreBluetooth on the Mac, `BluetoothGatt` on Android) that only moves bytes; the Mac reaches Go through `gocryptfs-lib` exports, Android through `core/mobile` (gomobile). Wake (spec phase 4) is not in this plan: it needs a Bluetooth sniffer to find the wake code first.

**Tech Stack:** Go 1.26 (stdlib only; protobuf fields read by hand), cgo exports, Swift + CoreBluetooth + SwiftUI, Kotlin + Jetpack Compose + gomobile.

**Spec:** `docs/superpowers/specs/2026-11-13-x5-camera-control-design.md`. Protocol source: [insta360-x5-toolkit `docs/x5-ble-protocol.md`](https://github.com/soul667/insta360-x5-toolkit/blob/main/docs/x5-ble-protocol.md) (MIT), implemented from its description, not copied.

## Global Constraints

- All Insta360 knowledge (UUIDs, command codes, frames, parsing) lives in Go. Swift and Kotlin hold no camera constants; they read them from `LinkSpec`.
- Bluetooth service `0000be80-0000-1000-8000-00805f9b34fb`; write `be81`; notify `be82`; battery service `180f`, level `2a19`; device name prefix `X5 `.
- Only command codes in the allowlist are ever sent: `0x03` TAKE_PICTURE, `0x04` START_CAPTURE, `0x05` STOP_CAPTURE, `0x0F` GET_CURRENT_CAPTURE_STATUS, `0x21` OPEN_CAMERA_WIFI. `0x0C` is DELETE_FILES and must be unreachable.
- Writes go out in chunks of at most 20 bytes.
- A command is never resent by the app after a timeout.
- Bytes the decoder does not understand are logged by length only.
- The Bluetooth half has an off switch; when off, no `Link` method is called.
- The camera's OSC address is `http://192.168.42.1`. Nothing in the app changes the Mac's Wi-Fi.
- Decrypted vault content never touches this feature; camera bytes never go to disk except as the user's own copies.
- Every change is logged in `aj-log.md` with why, and committed.

## Review Focus

1. **A destructive or unknown command code**: `0x0C` or any code outside the allowlist must fail before a byte is written (test in Task 1).
2. **Fragmented and joined notifications**: a frame split across 20-byte chunks, two frames in one chunk, and a chunk ending mid-length-prefix must all decode exactly (test in Task 1).
3. **A notification that looks like a reply**: a camera notification (flag `0xF4`) whose sequence equals a pending request's must not complete it (test in Task 2).
4. **The camera disappears mid-command**: pending requests fail with `unreachable` at once, the keep-alive stops, and a late reply is dropped (test in Task 2).
5. **Bluetooth denied, off, or switched off in settings**: no scan and no `Link` call; the UI says why and Wi-Fi controls still work (tests in Tasks 4, 6 and 9).

## File Structure

| File | Responsibility |
|---|---|
| `core/camera/insta360/frame.go` | Network frame encode/decode, 20-byte chunking, reassembly, command allowlist |
| `core/camera/insta360/pb.go` | Minimal protobuf field reader (varint and length-delimited) |
| `core/camera/insta360/link.go` | `Link` interface and `LinkSpec` |
| `core/camera/insta360/ble.go` | `BLE` session: sync, keep-alive, request/reply, notifications, battery |
| `core/camera/insta360/osc.go` | `OSC` client: info, state, options, capture, live preview |
| `core/camera/insta360/controller.go` | `Camera`: routing, merged `Status`, events, settings list |
| `core/camera/insta360/testdata/` | Frames recorded from the user's X5 in Task 0 |
| `gocryptfs-lib/camera.go`, `shim.h`, `CLibGocryptfs/libgocryptfs.h`, `ctest/api_test.c` | Mac exports |
| `ImageThat/Services/CameraLink.swift` | CoreBluetooth scan, connect, write, notify |
| `ImageThat/Services/CameraBridge.swift` | Typed exports, published camera list and status |
| `ImageThat/Views/CameraPanel.swift`, `SidebarView.swift` | Cameras section and panel |
| `core/mobile/camera.go` | gomobile bindings |
| `android/app/src/main/java/ai/alertd/imagethat/camera/*.kt` | Android link, Wi-Fi join, view model, screen |

---

### Task 0: Device tests on the user's X5 (throwaway probes)

Probes live in the session scratchpad, never in the repo. Only recorded frames and findings are kept. Needs the user, the X5 on and nearby, and later the Mac on the X5's Wi-Fi.

**Files:**
- Create: `core/camera/insta360/testdata/ble/*.hex` (one exchange per file: lines `> <hex>` written, `< <hex>` received)
- Modify: `docs/superpowers/specs/2026-11-09-insta360-wifi-research.md` (a "Control, 2026-11-13" paragraph)

- [ ] **Step 1: Bluetooth status probe.** A scratch CoreBluetooth app (as the earlier `BLEScan.app`) connects to `X5 …`, subscribes to `be82`, writes SYNC `11000000060000` + `syNceNdinS`, sends KEEPALIVE `07000000050000` every 2 s, sends `0x0F` with seq 1, reads `2a19`. Record to `testdata/ble/status.hex`. Pass: SYNC echoed, a `0xC8` reply with seq 1, a battery percentage.
- [ ] **Step 2: Shutter probe.** With the user watching the camera: `0x03`, then `0x04`, wait 5 s, `0x05`. Record `photo.hex`, `record.hex`. Pass: three `0xC8` replies, the stop reply holds a `.insv` path, `0x2010` notifications seen.
- [ ] **Step 3: Hold probe.** Keep-alive only for 10 minutes. Pass: still connected. Record whether the camera slept, dropped or restarted.
- [ ] **Step 4: Wi-Fi on.** Send `0x21`; note the SSID that appears.
- [ ] **Step 5: OSC probe.** User joins the X5's Wi-Fi. With `curl`: `/osc/state`; `camera.getOptions` for `captureMode`, `captureModeSupport`, `remainingSpace`, `batteryLevel`, `previewFormat`, `previewFormatSupport`; one `camera.setOptions` of `captureMode`; `camera.takePicture`; `camera.startCapture` / `camera.stopCapture`; `camera.getLivePreview` for 3 s into a file. Save each reply in `testdata/osc/<command>.json` (preview: first 64 KB only, `preview.bin`).
- [ ] **Step 6: Both links.** Repeat step 1 while on the X5's Wi-Fi. Pass: Bluetooth still answers.
- [ ] **Step 7: Mac advertising.** A scratch `CBPeripheralManager` tries to advertise `CBAdvertisementDataManufacturerDataKey`; record whether macOS drops it.
- [ ] **Step 8: Record findings** in the research report, including which OSC options were settable. **Decisions this fixes:** any step 1–2 failure moves that control to OSC in Task 4's route table; a step 5 preview failure removes preview from Tasks 6, 7, 9, 10; a step 6 failure makes the controller drop Bluetooth while Wi-Fi is in use. Update this plan's later tasks before starting Task 1.
- [ ] **Step 9: Commit** `testdata/`, the report and `aj-log.md`.

### Task 1: Frames, chunking and the allowlist

**Files:** Create `core/camera/insta360/frame.go`, `pb.go`; Test `frame_test.go`, `pb_test.go`

**Interfaces:**
- Produces:
  - `type Code uint16`; constants `TakePicture=0x03, StartCapture=0x04, StopCapture=0x05, CaptureStatus=0x0F, OpenWiFi=0x21`; notification codes `NoteCaptureStatus=0x2010, NoteStorageUpdate=0x2006`
  - `func EncodeMessage(code Code, seq uint32, body []byte) ([]byte, error)` — errors with `ErrNotAllowed` for codes outside the allowlist
  - `func EncodeSync() []byte`, `func EncodeKeepAlive() []byte`
  - `func Chunks(frame []byte) [][]byte` — at most 20 bytes each
  - `type Frame struct { Type byte; Code Code; Seq uint32; Flags byte; Body []byte }`
  - `type Reassembler struct{...}`; `func (r *Reassembler) Push(chunk []byte) ([]Frame, error)`
  - `func Field(body []byte, path ...int) (value []byte, varint uint64, ok bool)` in `pb.go`

- [ ] **Step 1: Write failing tests**
  - `TestEncodeStartCapture`: `EncodeMessage(StartCapture, 1, nil)` equals `10000000 040000 0400 02 010000 80 0000`.
  - `TestEncodeSync`: equals `11000000 060000` + `syNceNdinS`.
  - `TestDeleteIsNotAllowed`: `EncodeMessage(0x0C, 1, nil)` and `EncodeMessage(0x08, 1, nil)` return `ErrNotAllowed`, nil bytes.
  - `TestChunks`: a 66-byte frame gives chunks of 20, 20, 20, 6 that join back to it.
  - `TestReassembleStopReply`: the 66-byte stop reply from the protocol doc §5.2, pushed in 20-byte chunks, yields one `Frame{Type:4, Code:0xC8, Seq:3, Flags:0x80}`; `Field(f.Body, 1, 1)` is `./DCIM/Camera01/VID_20261009_144131_00_054.insv`.
  - `TestReassembleJoinedAndSplit`: a KEEPALIVE and the §5.3 status reply in one push, then a frame split after 2 bytes of its length prefix: three frames, in order.
  - `TestReassembleRejectsBadLength`: a length below 5 or above 64 KiB returns an error and resets.
  - Every `testdata/ble/*.hex` received line decodes without error.
- [ ] **Step 2: Run** `cd core && go test ./camera/insta360/ -run 'Encode|Delete|Chunk|Reassemble'` — FAIL (undefined).
- [ ] **Step 3: Implement** to the layouts in the protocol doc §2; the length includes its own 4 bytes; seq is uint24 LE; flags `0x80` on writes.
- [ ] **Step 4: Run** the same command — PASS. Run `go vet ./camera/...`.
- [ ] **Step 5: Commit.**

### Task 2: The Bluetooth session

**Files:** Create `link.go`, `ble.go`; Test `ble_test.go` (with a fake `Link` in the test file)

**Interfaces:**
- Consumes: Task 1.
- Produces:
  - `type Link interface { Write(char string, data []byte) error; Read(char string) ([]byte, error); Close() error }`
  - `type LinkSpec struct { NamePrefix, Service, Write, Notify, BatteryService, BatteryLevel string }`; `func Spec() LinkSpec`
  - `type BLE struct{...}`; `func NewBLE(l Link, onNote func(Frame), log func(string)) *BLE`
  - `func (b *BLE) Start() error` (sync, then keep-alive every 2 s), `func (b *BLE) Deliver(char string, chunk []byte)`, `func (b *BLE) Detached(err error)`
  - `func (b *BLE) Do(ctx context.Context, code Code, body []byte) (Frame, error)` — `ErrRejected` with the status on a non-200 reply, `ErrTimeout` after 5 s, `ErrUnreachable` once detached
  - `func (b *BLE) Battery() (int, error)` — reads `2a19`, returns 0–100

- [ ] **Step 1: Write failing tests**
  - `TestStartSendsSyncThenKeepAlive`: fake clock; the first write is SYNC; after 4 s two KEEPALIVE frames were written.
  - `TestDoMatchesReplyBySeq`: two concurrent `Do`s; replies delivered in reverse order reach the right caller.
  - `TestNotificationDoesNotCompleteRequest`: a `0x2010` frame with flag `0xF4` and the pending seq goes to `onNote`; the request is still pending.
  - `TestTimeoutDoesNotResend`: no reply; `Do` returns `ErrTimeout` after 5 s; exactly one message frame was written.
  - `TestDetachFailsPending`: `Detached(err)` makes a pending `Do` return `ErrUnreachable` at once, stops keep-alives, and a late reply is ignored without panic.
  - `TestSilentCameraDetaches`: no frame at all from the camera for 10 s (it normally sends a keep-alive every second) closes the link and fails pending requests with `ErrUnreachable`. The platform link keeps scanning and attaches again when the camera reappears, which is the spec's "reopened once".
  - `TestRejected`: a reply with code `0x0190` returns `ErrRejected` naming 400.
  - `TestUnknownFrameLoggedByLength`: an unknown frame type logs `unknown frame, 10 bytes` and nothing in hex.
  - `TestBattery`: fake `Read("2a19")` returning `[]byte{57}` gives 57.
  - The recorded `status.hex`, `photo.hex`, `record.hex` exchanges replay through the fake link and produce the same writes.
- [ ] **Step 2: Run** `cd core && go test ./camera/insta360/ -run 'Start|Do|Notification|Timeout|Detach|Rejected|Unknown|Battery'` — FAIL.
- [ ] **Step 3: Implement.** Seq starts at 1 and wraps at 2^24. Writes go through `Chunks`. A reply is a type-4 frame with flags `0x80` whose seq is pending.
- [ ] **Step 4: Run** — PASS; also `go test -race ./camera/...`.
- [ ] **Step 5: Commit.**

### Task 3: The OSC client

**Files:** Create `osc.go`; Test `osc_test.go` (an `httptest.Server` serving `testdata/osc/*`)

**Interfaces:**
- Produces:
  - `type OSC struct{ Base string; HTTP *http.Client }`; `func NewOSC(base string) *OSC`
  - `func (o *OSC) Reachable(ctx context.Context) bool` — `/osc/info` within 1 s
  - `func (o *OSC) Options(ctx context.Context, names []string) (map[string]json.RawMessage, error)`
  - `func (o *OSC) SetOption(ctx context.Context, name string, value any) error`
  - `func (o *OSC) Execute(ctx context.Context, name string) error` — only `camera.takePicture`, `camera.startCapture`, `camera.stopCapture`; any other name is `ErrNotAllowed`
  - `func (o *OSC) Preview(ctx context.Context, frame func(jpeg []byte)) error` — parses the `getLivePreview` multipart JPEG stream until ctx ends

- [ ] **Step 1: Write failing tests**
  - `TestOptionsParsesRecordedReply` against `testdata/osc/getOptions.json`.
  - `TestSetOptionSendsBody`: the server sees `{"name":"camera.setOptions","parameters":{"options":{"captureMode":"video"}}}`.
  - `TestExecuteRejectsOthers`: `Execute(ctx, "camera.delete")` is `ErrNotAllowed` and the server saw no request.
  - `TestOSCErrorReply`: a reply with `"state":"error"` returns its `error.code`.
  - `TestPreviewFrames`: the server streams `preview.bin`; at least one frame starts `FFD8` and ends `FFD9`; cancelling ctx returns within 1 s.
  - `TestReachableTimesOut`: a server that hangs gives false within 1.5 s.
- [ ] **Step 2: Run** `cd core && go test ./camera/insta360/ -run 'Options|SetOption|Execute|OSC|Preview|Reachable'` — FAIL.
- [ ] **Step 3: Implement.** POST JSON to `/osc/commands/execute`. Preview reads the boundary from the `Content-Type` header.
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit.**

### Task 4: The controller

**Files:** Create `controller.go`; Test `controller_test.go`

**Interfaces:**
- Consumes: Tasks 2 and 3.
- Produces:
  - `type Status struct { ID, Name string; Bluetooth, WiFi, Recording bool; RecordingSince time.Time; Battery int; FreeBytes int64; LastFile, Error string }` (`Battery` and `FreeBytes` are -1 when unknown)
  - `type Setting struct { Key, Label, Value string; Choices []string; NeedsWiFi bool }`
  - `type Event struct { Kind, ID string }` with kinds `status`, `preview`
  - `type Options struct { Bluetooth bool; OSCBase string; Emit func(Event); Log func(string) }`
  - `type Cameras struct{...}`; `func New(o Options) *Cameras`
  - `func (c *Cameras) Attach(name string, l Link) (id string, err error)` — returns `ErrBluetoothOff` without touching `l` when `Bluetooth` is false
  - `func (c *Cameras) Deliver(id, char string, chunk []byte)`, `func (c *Cameras) Detached(id string, err error)`
  - `func (c *Cameras) Status(id string) (Status, error)`, `func (c *Cameras) List() []Status`
  - `func (c *Cameras) Shutter(ctx context.Context, id, action string) error` — action `photo`, `start` or `stop`
  - `func (c *Cameras) Settings(ctx context.Context, id string) ([]Setting, error)`, `func (c *Cameras) Set(ctx context.Context, id, key, value string) error`
  - `func (c *Cameras) WiFiOn(ctx context.Context, id string) error`
  - `func (c *Cameras) PreviewStart(id string) error` (`ErrWiFiNotJoined` when OSC is not reachable), `func (c *Cameras) PreviewStop(id string)`, `func (c *Cameras) PreviewFrame(id string) []byte` (latest JPEG)
  - `func (c *Cameras) SetBluetooth(on bool)` — off detaches every camera and closes its link

Route table (from Task 0; edit if Task 0 moved anything): shutter and recording state over Bluetooth, else OSC if reachable; battery over Bluetooth `2a19`, else OSC `batteryLevel`; free space and settings over OSC only; preview over OSC only.

- [ ] **Step 1: Write failing tests**
  - `TestBluetoothOffMakesNoLinkCalls`: `Options{Bluetooth:false}`; `Attach` returns `ErrBluetoothOff`; the fake link recorded zero calls; `Settings` still works against the fake OSC server.
  - `TestShutterRoutes`: with Bluetooth attached, `start` writes `0x04` and OSC saw nothing; detached and OSC reachable, `start` calls `camera.startCapture`; neither, the error is `ErrNoRoute`.
  - `TestRecordingFromNotifications`: a `0x2010` body `08 01` sets `Recording` and `RecordingSince`; `08 00` clears them; a `status` event is emitted each time.
  - `TestStopSetsLastFile`: the recorded stop reply sets `LastFile` to the `.insv` path.
  - `TestSettingsFromOptions`: the recorded options give a `captureMode` setting with its choices, `NeedsWiFi` true.
  - `TestPreviewNeedsWiFi`: OSC unreachable gives `ErrWiFiNotJoined`.
  - `TestDetachedCameraKeptUntilGone`: `Detached` sets `Bluetooth` false; `List` keeps it for 30 s on a fake clock, then drops it.
- [ ] **Step 2: Run** `cd core && go test ./camera/... -race` — FAIL.
- [ ] **Step 3: Implement.** On attach: `BLE.Start`, a `0x0F` status query, a battery read, then battery again every 60 s.
- [ ] **Step 4: Run** — PASS. Then run all three modules: `make core-test golib-test web-test`.
- [ ] **Step 5: Commit.**

### Task 5: Mac exports

**Files:** Create `gocryptfs-lib/camera.go`; Modify `gocryptfs-lib/shim.h`, `CLibGocryptfs/libgocryptfs.h`, `gocryptfs-lib/ctest/api_test.c`; Test `gocryptfs-lib/camera_test.go`

**Interfaces:**
- Consumes: Task 4.
- Produces (C, results as JSON `char*` in the existing `{"ok":…}` / `{"error":"<code>: …"}` shape, freed with `SourceFree`):
  - callbacks `CameraLinkWriteFn(ctx, int64 link, const char* chr, const void* data, int64 n) -> char*`, `CameraLinkReadFn(ctx, int64 link, const char* chr) -> DecryptResult`, `CameraLinkCloseFn(ctx, int64 link)`, and `SourceEmitFn` for events
  - `CameraInit(callbacks, int bluetooth)`, `CameraLinkSpec()`, `CameraAttach(const char* name, int64 link)` → id, `CameraDeliver(const char* id, const char* chr, const void* data, int64 n)`, `CameraDetached(const char* id, const char* err)`, `CameraList()`, `CameraStatus(id)`, `CameraShutter(id, action)`, `CameraSettings(id)`, `CameraSet(id, key, value)`, `CameraWiFiOn(id)`, `CameraPreviewStart(id)`, `CameraPreviewStop(id)`, `CameraPreviewFrame(id)` → `DecryptResult` with the JPEG, `CameraSetBluetooth(int on)`
  - error codes: `bluetooth_off`, `no_route`, `wifi_not_joined`, `timeout`, `unreachable`, `rejected`, `not_allowed`

- [ ] **Step 1: Write failing tests** in `camera_test.go` through the shim test helpers, with a Go fake link behind the callbacks: attach, status JSON, shutter writes `0x04`, `CameraSetBluetooth(0)` closes the link, each error code above appears for its case. Add `CameraLinkSpec` and `CameraList` checks to `ctest/api_test.c`.
- [ ] **Step 2: Run** `make golib-test` — FAIL.
- [ ] **Step 3: Implement**, with callbacks run through `onOwnThread` like the source host.
- [ ] **Step 4: Run** `make golib-test` — PASS.
- [ ] **Step 5: Commit.**

### Task 6: Mac Bluetooth link and bridge

**Files:** Create `ImageThat/Services/CameraLink.swift`, `ImageThat/Services/CameraBridge.swift`; Modify `ImageThat/Resources/Info.plist`, `ImageThat/App/AppState.swift`; Test `Tests/IntegrationTest.swift` (`CameraTest`)

**Interfaces:**
- Consumes: Task 5.
- Produces: `@MainActor final class CameraBridge: ObservableObject` with `@Published var cameras: [CameraStatus]`, `@Published var bluetoothProblem: String?`, and `shutter(_ id: String, _ action: String) async throws`, `settings(_ id:) async throws -> [CameraSetting]`, `set(_ id:, key:, value:) async throws`, `wifiOn(_ id:) async throws`, `startPreview(_ id:) async throws`, `stopPreview(_ id:)`, `previewFrame(_ id:) -> Data?`, `setBluetooth(_ on: Bool)`. `CameraLink` takes a `CameraLinkSpec` and scans for the service, connects names with its prefix, subscribes to `notify`, and forwards notifications to `CameraDeliver`.

- [ ] **Step 1: Write failing tests** in `CameraTest` with a fake central (protocol `CameraCentral` that `CameraLink` uses, real one wraps `CBCentralManager`): a discovered `X5 3SE4WG` is connected and attached; a notification reaches Go; a write callback reaches the fake peripheral; `bluetoothProblem` is set for `.unauthorized` and `.poweredOff` and no scan starts; `setBluetooth(false)` stops scanning and disconnects.
- [ ] **Step 2: Run** `make test-logic` — FAIL.
- [ ] **Step 3: Implement.** Add `NSBluetoothAlwaysUsageDescription` ("ImageThat uses Bluetooth to control your camera."). `AppState` creates the bridge at launch with the saved Bluetooth setting (default on). All Go calls run off the main thread, as `SourceBridge` does.
- [ ] **Step 4: Run** `make test-logic` — PASS.
- [ ] **Step 5: Commit.**

### Task 7: Mac Cameras section and panel

**Files:** Create `ImageThat/Views/CameraPanel.swift`; Modify `ImageThat/Views/SidebarView.swift`, `ImageThat/App/AppState.swift`, `ImageThat/Views/PreferencesView.swift`; Test `Tests/IntegrationTest.swift`

- [ ] **Step 1: Write failing tests** for `CameraPanelModel` (the panel's logic, testable without views): battery `-1` shows "—"; recording shows elapsed time from `RecordingSince`; the shutter button reads "Stop" while recording; a `no_route` error disables the shutter with "Not connected"; settings with `NeedsWiFi` and no Wi-Fi are disabled with "Join the camera's Wi-Fi to change this"; Live Preview first shows the notice "Your Mac will leave the internet while it is on the camera's Wi-Fi." and then, on `wifi_not_joined`, "Join the Wi-Fi network named <SSID> on your Mac".
- [ ] **Step 2: Run** `make test-logic` — FAIL.
- [ ] **Step 3: Implement** the sidebar section (shown only when `cameras` is non-empty or `bluetoothProblem` is set), the panel (shutter, status, settings menus, Turn On Camera Wi-Fi, Live Preview polling `previewFrame` at 10 fps while visible), and a Settings toggle "Control cameras over Bluetooth".
- [ ] **Step 4: Run** `make test-logic` — PASS; `make run` and check the panel with the X5 by hand: status, photo, record start/stop, a setting, preview.
- [ ] **Step 5: Commit.**

### Task 8: Android bindings

**Files:** Create `core/mobile/camera.go`; Test `core/mobile/camera_test.go`

**Interfaces:**
- Consumes: Task 4.
- Produces (gomobile-safe types only):
  - `type CameraLink interface { Write(char string, data []byte) error; Read(char string) ([]byte, error); Close() error }`
  - `type CameraListener interface { OnEvent(kind, id string) }`
  - `type Cameras struct`; `func NewCameras(bluetooth bool, l CameraListener) *Cameras`
  - methods `LinkSpecJSON() string`, `Attach(name string, link CameraLink) (string, error)`, `Deliver(id, char string, data []byte)`, `Detached(id, err string)`, `ListJSON() string`, `StatusJSON(id string) (string, error)`, `Shutter(id, action string) error`, `SettingsJSON(id string) (string, error)`, `Set(id, key, value string) error`, `WiFiOn(id string) error`, `PreviewStart(id string) error`, `PreviewStop(id string)`, `PreviewFrame(id string) []byte`, `SetBluetooth(on bool)`
  - errors cross as messages prefixed with the Task 5 codes, as `core/mobile` already does

- [ ] **Step 1: Write failing tests**: a Go fake `CameraLink` attached through `Cameras`; JSON shapes match Task 5's; error message prefixes.
- [ ] **Step 2: Run** `cd core && go test ./mobile/ -run Camera` — FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** — PASS; `make android-aar` builds.
- [ ] **Step 5: Commit.**

### Task 9: Android Bluetooth link and Wi-Fi join

**Files:** Create `android/app/src/main/java/ai/alertd/imagethat/camera/CameraLink.kt`, `CameraWifi.kt`, `CameraRepository.kt`; Modify `AndroidManifest.xml`, `app/src/test/.../ManifestHardeningTest.kt`; Test `app/src/test/.../camera/CameraRepositoryTest.kt`

- [ ] **Step 1: Write failing tests**
  - `ManifestHardeningTest.onlyExpectedPermissions` now expects `BLUETOOTH_SCAN` (with `usesPermissionFlags="neverForLocation"`), `BLUETOOTH_CONNECT`, `CHANGE_NETWORK_STATE`, plus `BLUETOOTH` and `BLUETOOTH_ADMIN` and `ACCESS_FINE_LOCATION` each with `maxSdkVersion="30"` (Android 10–11 scanning).
  - `CameraRepositoryTest` with a fake scanner and fake Go `Cameras`: permissions denied means no scan and a `problem` of "Allow Nearby devices to control your camera"; a found `X5 …` is attached; Bluetooth switched off in settings detaches and stops scanning.
- [ ] **Step 2: Run** `make android-test` — FAIL.
- [ ] **Step 3: Implement.** `CameraLink` wraps `BluetoothGatt` with a serial write queue (one write in flight). `CameraWifi` requests the camera network with `WifiNetworkSpecifier` (SSID from the user, password typed on first use and held in memory only) and calls `ConnectivityManager.bindProcessToNetwork` so Go's HTTP uses it; it unbinds on leaving the screen.
- [ ] **Step 4: Run** `make android-test` — PASS.
- [ ] **Step 5: Commit.**

### Task 10: Android camera screen

**Files:** Create `android/app/src/main/java/ai/alertd/imagethat/ui/CameraScreen.kt`, `CameraViewModel.kt`; Modify `ui/AppNav.kt` (route `camera`), `ui/HomeScreen.kt` (a Cameras entry); Test `app/src/test/.../ui/CameraViewModelTest.kt`

- [ ] **Step 1: Write failing tests** for `CameraViewModel` with the same cases as Task 7's `CameraPanelModel`, plus: Join Wi-Fi asks for the password once per session.
- [ ] **Step 2: Run** `make android-test` — FAIL.
- [ ] **Step 3: Implement** the screen: status, shutter, settings, Turn On Camera Wi-Fi, Join, Live Preview (polling `PreviewFrame` at 10 fps).
- [ ] **Step 4: Run** `make android-test` — PASS; `make android-debug`, install on a phone, and check every control with the X5 by hand.
- [ ] **Step 5: Commit.**

### Task 11: Finish

- [ ] **Step 1:** Run `make core-test golib-test web-test test-logic android-test`. All pass, except Android CI's standing emulator failures (memory note).
- [ ] **Step 2:** Add the hand-test results for both apps to the research report and `aj-log.md`.
- [ ] **Step 3: Commit.**
