# Control the Insta360 X5 from ImageThat

## Purpose

Control the X5 from ImageThat on the Mac and on Android: take a photo, start
and stop recording, see the camera's status, change its settings, and see a
live preview. Later, wake it from standby on Android. All camera logic is in
Go and shared by both apps.

Success: with the X5 switched on near the Mac, it appears in the sidebar;
the panel shows its battery, free space and whether it is recording; the
shutter works; and the Mac stays on the internet the whole time. Live preview
works after joining the camera's Wi-Fi.

## Decisions made with the user

| Question | Decision |
|---|---|
| Controls | Shutter, status, settings and live preview |
| Route | Both Bluetooth and Wi-Fi |
| Which route does what | Shutter, status and settings over Bluetooth, so the Mac stays online. Live preview and files over Wi-Fi. A control Bluetooth cannot do on the user's firmware falls back to Wi-Fi |
| Wake | Not on the Mac. On Android, as the last phase, if a wake code can be found |
| Code layout | All Insta360 logic in one shared Go package. Each app supplies only a thin Bluetooth link that moves bytes |
| Order | Device tests first, then Mac Bluetooth control, Wi-Fi preview, Android, wake |

## What is known, and how well

Labels as in the research report: **V** verified on this X5, **D** documented by
the vendor or platform, **C** community-reported, unlabelled is reasoning.

| Fact | Evidence |
|---|---|
| The X5 advertises over Bluetooth LE as `X5 3SE4WG` with service `BE80`; a connection needs no pairing; characteristics `BE81` (read, write), `BE82` (notify), `BE83` (read) | V, 2026-11-13, nothing written |
| Commands go to `BE81` and replies and events come back on `BE82`; a keep-alive is needed | C, [insta360_remote_controller](https://github.com/wilds/insta360_remote_controller), model not stated |
| On the X5, start and stop recording, photo, highlight marker and a status query work over Bluetooth after a handshake with a 1 Hz heartbeat; the X5's message framing differs from the X3 and X4; battery, storage and mode were not implemented | C, [insta360-x5-toolkit](https://github.com/soul667/insta360-x5-toolkit), two X5s on 2026-10 firmware |
| No remote wake was achieved on the X5 by that project | C, same |
| The OSC API over the camera's Wi-Fi is documented for the X5 and includes commands for capture and options | D, [OSC API](https://github.com/Insta360Develop/Insta360-Developer_Docs/blob/HEAD/docs/en/sdk/x-ace-go/osc/api.md). Only `/osc/info`, `/osc/state` and `camera.listFiles` were tried on this X5 (V) |
| Whether the X5 honours OSC capture, options and live preview | Unknown |
| While on the X5's Wi-Fi, the Mac had no internet route | V |
| The camera has a **Bluetooth Wakeup** setting (Settings, General on the X5) that lets it be woken from standby | D, [X Series: Bluetooth Wakeup](https://onlinemanual.insta360.com/x6-user-manual/en-us/operating-tutorials/step/bluetooth-wakeup) |
| Insta360's app can wake X-series cameras from an iPhone only, not Android; its GPS remotes can wake them after pairing; wake takes about 20 s | D, [app: Bluetooth Wakeup](https://onlinemanual.insta360.com/app/en-us/operation-tutorial/camera-connection/bluetooth-wakeup), [remote FAQ](https://onlinemanual.insta360.com/gpspreviewremote/en-us/faq/wakeup) |
| An older remote woke cameras with a code in its Bluetooth advertisement's manufacturer data, which differs per model | C, [Chwalek](https://medium.com/@patrickchwalek/ble-control-of-insta360-cameras-7bf6894648a4), not the X5 |
| macOS lets an app advertise only a local name and service UUIDs, so it cannot send a manufacturer-data wake code | Apple's `CBPeripheralManager` API, from knowledge, untested here |
| Android can advertise manufacturer data | `BluetoothLeAdvertiser`, from knowledge, untested here |

**The Bluetooth command protocol is unpublished.** Using it is interoperability
work from reverse-engineered descriptions, which Insta360's consumer terms bar
(research report, section 2). The user chose to include it. It is kept
separable so it can be switched off or removed without touching the Wi-Fi half,
and it is implemented from descriptions, never by copying code without a
licence that allows it.

## Scope

Included: the X5 only; status, shutter, settings and live preview; the Mac and
Android apps; wake on Android as the last phase.

Not included: other Insta360 models or GoPro; a camera abstraction shared with
other brands (none until a second backend exists); waking from the Mac; firmware
updates; deleting files on the camera; changing the camera's Wi-Fi password;
the web server.

## Architecture

```
               core/camera/insta360  (Go, shared)
  ┌───────────────────────────────────────────────────────────┐
  │ Controller ── picks the route per control, merges status, │
  │   │           emits events                                │
  │   ├── BLE protocol: frames, handshake, heartbeat,         │
  │   │   commands, notifications ──▶ uses Link               │
  │   ├── OSC client: HTTP to 192.168.42.1                    │
  │   └── Wake: builds the advertisement ──▶ uses Advertiser  │
  └───────────────────────────────────────────────────────────┘
        ▲ Link                     ▲ Link + Advertiser
  Mac: Swift CoreBluetooth    Android: Kotlin Bluetooth
        ▲                          ▲
  gocryptfs-lib exports       core/mobile (gomobile)
```

### Go: `core/camera/insta360`

It depends on nothing in `core/source`, because Android does not use the
source manager.

| Unit | What it does |
|---|---|
| `link.go` | The interfaces the platform supplies: `Link` (scan for a name prefix, connect, write to a characteristic, deliver notifications, report disconnects) and `Advertiser` (broadcast given manufacturer data for a time) |
| `ble.go` | The X5 Bluetooth protocol over a `Link`: framing, the handshake, the 1 Hz heartbeat, a request and reply matcher with timeouts, and decoding of events such as "recording stopped, file X" |
| `osc.go` | The OSC client: `/osc/info`, `/osc/state`, `camera.getOptions`, `camera.setOptions`, `camera.takePicture`, `camera.startCapture`, `camera.stopCapture`, and live preview if the X5 offers it |
| `wake.go` | Builds the X5 wake advertisement, once its contents are known (phase 4) |
| `controller.go` | One camera's state: which links are up, the merged status, the route for each control, and events to the app |
| `settings.go` | The settings the panel offers, as a list of options with allowed values, filled from what the camera reports. The UI draws whatever the list holds, as the Add Source form does |

The route for each control is fixed by the decision above: Bluetooth first,
then Wi-Fi if Bluetooth cannot do it and Wi-Fi is joined. Live preview is
Wi-Fi only.

### Exports

The same calls on both platforms: `CameraStart(link)`, `CameraStatus(id)`,
`CameraShutter(id, action)`, `CameraSettings(id)`, `CameraSet(id, key, value)`,
`CameraPreviewStart(id)` and `CameraPreviewStop(id)`, `CameraWake(name)` (Android),
and `CameraStop(id)`. Status, events and preview frames reach the app through
the existing emit callback on the Mac and a listener interface in
`core/mobile`.

### Platform links

They hold no Insta360 knowledge: no UUID other than the ones Go passes in, no
command bytes, no parsing.

- **Mac:** `Services/CameraLink.swift` over CoreBluetooth. The app's
  `Info.plist` gains `NSBluetoothAlwaysUsageDescription`.
- **Android:** a Kotlin `CameraLink` over `BluetoothGatt` and a `CameraAdvertiser`
  over `BluetoothLeAdvertiser`, with the Bluetooth scan, connect and advertise
  permissions requested when the camera screen first opens.

### UI

- **Mac:** a **Cameras** sidebar section that lists an X5 while it is in range
  and on. Its panel has the shutter, the status (battery, free space,
  recording time) and the settings menus. **Live Preview** first says the Mac
  will leave the internet while joined to the camera's Wi-Fi, then shows the
  preview once the camera answers on `192.168.42.1`.
- **Android:** a camera screen with the same controls. It joins the camera's
  Wi-Fi itself through `WifiNetworkSpecifier`, and offers **Wake** once phase 4
  works.

Copying files is unchanged: the USB drive, or a later Wi-Fi source.

## Phases

### Phase 0: device tests (throwaway code, kept out of the product)

On the user's X5, with results added to the research report:

1. **Bluetooth status:** connect, handshake, heartbeat, the status query. No
   capture command until this works.
2. **Bluetooth shutter:** photo, start, stop; check the "file X" event.
3. **Bluetooth over time:** stay connected for 10 minutes with heartbeats only.
   Does the camera hold the link, sleep or restart (it was seen restarting by
   itself during the Wi-Fi tests)?
4. **Wi-Fi OSC:** `getOptions`, one `setOptions`, `takePicture`, `startCapture`,
   `stopCapture`, and live preview.
5. **Both at once:** Bluetooth stays connected while the Mac is on the
   camera's Wi-Fi.
6. **Mac advertising:** confirm the Mac cannot put manufacturer data in an
   advertisement.

A failure in steps 1 to 3 moves those controls to Wi-Fi. A failure in step 4
leaves live preview out. A failure in step 5 makes the panel use one link at a
time.

### Phase 1: Go package and Mac Bluetooth control

`link.go`, `ble.go`, `controller.go`, `settings.go`; the Mac link, exports,
sidebar section and panel without preview.

### Phase 2: Wi-Fi

`osc.go`; live preview in the panel; fallback for controls Bluetooth cannot do.

### Phase 3: Android

The Kotlin link, `core/mobile` bindings and the camera screen.

### Phase 4: wake on Android

Find the X5's wake advertisement by recording what Insta360's GPS remote or
iPhone app broadcasts while waking the camera, with Bluetooth Wakeup on. This
needs a Bluetooth sniffer, such as an nRF52840 USB dongle. Then `wake.go` and
the Android advertiser. If the camera wakes only for a device it has paired
with, and pairing cannot be done from Android, wake stays out and this is
recorded.

## Errors

| Case | Behaviour |
|---|---|
| Camera out of range or switched off | The row goes away after the link drops and no advertisement is seen for 30 s; the panel says the camera is not reachable |
| A command times out | It is reported in the panel and not retried; a shutter press is never sent twice by the app |
| The heartbeat stops being answered | The link is closed and reopened once; after that the camera is shown as unreachable |
| Bluetooth permission denied | The Cameras section shows how to allow it, and nothing scans |
| A control with no working route | Its button is disabled with the reason, such as "Join the camera's Wi-Fi to change this" |
| Live preview requested, not on the camera's Wi-Fi | The panel says which network to join; nothing changes the Mac's Wi-Fi |
| A reply the decoder does not understand | Logged with its length only, never its bytes, and ignored |

## Testing

- **Go, with a fake `Link`:** framing and handshake against recorded exchanges
  from phase 0; heartbeat timing; request and reply matching with timeouts; a
  dropped link; status decoding; route selection for each control with each
  combination of links up.
- **Go, with a fake OSC server:** each command, error replies, and preview
  frames.
- **Bluetooth off switch:** with it off, no `Link` call is ever made and Wi-Fi
  controls still work.
- **Mac:** integration tests with a fake link; by hand on the X5 for each
  control.
- **Android:** instrumented tests with a fake link; by hand on a phone with the
  X5.
