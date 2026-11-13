# Build a narrow Insta360 Wi-Fi copier

**Yes, ImageThat can browse an Insta360 X5 over the camera's Wi-Fi and copy its files, and a narrow version is worth building, provided one test passes first.** A Mac on the camera's network listed video through the officially documented OSC API, read files with HTTP Range, and resumed an interrupted copy with a byte-identical result, at about 17 to 33 MB/s, with no SDK and no pairing. Build it on OSC and plain HTTP, X5 first, with no SDK and no reverse-engineered protocol. The camera stopped answering about two minutes after the last transfer in all three test runs, and no transfer ran longer than about 30 seconds, so **nobody yet knows whether an active multi-minute download keeps the X5 connected**. The tester also saw the camera shut down and restart by itself, which the probe did not measure. Those two questions could change this recommendation, and the test plan at the end settles them. For the main goal of getting large files into an encrypted vault, USB or a card reader is the sturdier route on X4 and X5: it avoids every network problem, and ImageThat's folder source and engine copy already handle it once the file formats are added. The format work is shared, so do it first. GoPro fits later as a second backend behind the same design, but it has its own open question, because HTTP Range is undocumented there.

## What this rests on

**Evidence labels.** Every finding is marked **verified on device**, **documented officially** (the vendor, Apple, Google or the FFmpeg project) or **community-reported**. Tables use V, D and C for these. Unlabelled statements are my own reasoning or facts read from the code at commit 1650cbe. Device results override any conflicting claim.

**Scope of the device test.** One Insta360 X5 on firmware A3_1.11.10.520_build1, in three runs of a read-only Python probe launched from Terminal, on one Mac with Wi-Fi only. The format inspection used a 0.54-second clip and its proxy. No photo was tested: `fileType: image` returned nothing in any run, and it is unconfirmed whether a photo existed. The card held at most 9 files, so paging past 20 entries was not exercised. Battery was 5% in the first run, then 10 to 11% and 16 to 17% and rising in the later two. **Nothing was tested on a GoPro or on any other Insta360 model.** Delete was not tested, and neither was ImageThat itself.

Several Insta360 web pages refused automated fetches, so a few official claims come from search excerpts. Those are marked "excerpt only".

## 1. Access routes: OSC plus plain HTTP is the only Wi-Fi route open to a Mac

Insta360 publishes Android, iOS and desktop SDKs plus OSC, and **the desktop SDK "connects to the camera over USB only" on Windows and Linux** (documented officially, [Desktop SDK overview](https://github.com/Insta360Develop/Insta360-Developer_Docs/blob/HEAD/docs/en/sdk/x-ace-go/desktop/guide.md)). No macOS Camera SDK exists, and whether the iOS binary could run under Catalyst is unknown because it is gated. OSC needs no vendor binary, and Insta360's own guidance for cross-language HTTP control points to it ([X Series SDK index](https://github.com/Insta360Develop/Insta360-Developer_Docs/blob/HEAD/docs/en/x/index.md)).

| Route | Models | List | Thumbnail | Download | Range read | Delete | Keep-alive | Documentation | From a macOS app |
|---|---|---|---|---|---|---|---|---|---|
| iOS SDK over Wi-Fi | X6, X5, X4 Air, X4, X3, X2, ONE X, ONE R, ONE RS, RS 1-Inch (D) | Yes (D) | No entry in the API doc | Yes (D) | Not documented | Not found in sections read | Heartbeat required; disconnect after about 30 s without one (D) | Good, but binaries gated | No |
| Android SDK over Wi-Fi | Same family (D) | Yes, paged (D) | Through Media SDK, slow (D) | Yes (D) | Not documented | Yes (D) | Not documented | Good, but binaries gated | No |
| Desktop SDK | Same family (D) | Yes (D) | Not established | Yes (D) | Not documented | Yes (D) | Not established | Good, but gated | No: USB only, no Mac build (D) |
| **OSC, port 80** | ONE X, X2, ONE R, ONE RS, X3, X4, X4 Air, X5, X6 (D); only X5 tested | **Yes, video included, 15 to 220 ms (V)** | Base64 in spec (D); **empty for video on X5 (V)** | Returns `fileUrl` (D, V) | See next row | `camera.delete` (D); untested | None documented; **`/osc/state` polling did not prevent the drop (V)** | Public, generic, old examples, no per-model table | **Yes** |
| **Plain HTTP file server, port 80** | Same as OSC (D); only X5 tested | Directory listing refused on X5 (V) | None; use the proxy or a Range read | **Yes, no handshake (V)** | **Yes on X5 (V)**; undocumented (D) | None | Unknown | `fileUrl` download documented; nothing on Range | **Yes** |
| Proprietary TCP, port 6666 | ONE RS, X3, X4, GO Ultra, Luna (C); X5 port is open (V), no protocol evidence | Yes (C) | Yes, raw NV12 (C) | Not used; projects download over HTTP (C) | n/a | Yes (C) | Sync, then about every 2 s (C) | None official; one-camera write-ups | Technically yes, not recommended |

On the X5, `/osc/info` answered with no SDK, application, app pairing or handshake, and `/osc/state` returned 200 with or without the `X-XSRF-Protected` header (verified on device). Three official-documentation gaps closed on the device: video **is** listed, `.lrv` proxies appear as separate entries next to their `.insv`, and Range works, with quirks covered in section 5.

Community work on port 6666 is thinner than its project count suggests, because most projects derive from one 2023 ONE RS effort, and no project claims X5 file access over it ([protocol write-up](https://github.com/akonstster/go-ultra-transfer/blob/HEAD/docs/PROTOCOL.md), community-reported, GO Ultra only). One user of the `insta360` Python package moved downloads off the socket onto HTTP after it crashed their stream ([Whitebox issue 488](https://gitlab.com/whitebox-aero/whitebox/-/issues/488), community-reported).

| Model | OSC named officially | Evidence beyond the model list | Wi-Fi password | USB |
|---|---|---|---|---|
| X5 | Yes (D) | **Device test, this report (V)** | Random, shown on camera (D) | USB 3.0, File Transfer mode (D) |
| X4 | Yes (D) | `insta360` package list and download, no firmware stated (C) | Random (D); one conflicting excerpt | USB 3.0 (D) |
| X3 | Yes (D) | Same package (C); disconnect and sleep issues (C) | Random (D); 88888888 in third-party guides (C) | USB 2.0, U-Disk (D) |
| ONE RS | Yes (D) | Origin of the 6666 work (C) | 88888888 (C) | U-Disk (D); speed class not established |
| ONE X2 | Yes (D) | `/osc/info` seen working in 2023 (C) | 88888888, not changeable (D) | USB 2.0, Desktop Mode (D) |
| ONE X | Yes (D) | None found | Viewable in settings (D) | Micro USB 2.0 (D) |

Treat every row except X5 as unproven. Insta360's OSC examples still use 2018 file names, so a model appearing on the list does not show each command behaves the same ([OSC API](https://github.com/Insta360Develop/Insta360-Developer_Docs/blob/HEAD/docs/en/sdk/x-ace-go/osc/api.md)). Two newer lines lack OSC altogether: GO Ultra and Ace Pro 2 report no `/osc/info` (community-reported, [ace-studio](https://github.com/dhaneshshanmugam36-alt/ace-studio/blob/HEAD/camera.py)).

## 2. Legal and licensing: OSC avoids the terms nobody could read

This is a general summary and not legal advice. Have a lawyer review any commercial release.

**The SDK use agreement could not be read.** It sits behind a logged-in application, so its terms on redistribution, commercial use, open-source compatibility, reverse engineering and disclosure are all unknown. An undated Insta360 blog excerpt mentions an NDA and a business licence (documented officially, excerpt only, possibly outdated, [Insta360 blog](https://insta360.com/blog/enterprise/insta360-sdk-online-application.html)), which would be awkward for an individual developer. The notes conflict on review time: one SDK FAQ page gives approval by email within three working days ([SDK FAQ](https://onlinemanual.insta360.com/developer/en-us/resource/sdk)), while another research pass found no published figure.

**OSC needs no Insta360 code in the app**, so SDK redistribution terms do not arise. The docs are public and no application is required to read them. No Insta360 page says outright that third-party OSC use is permitted, and whether site or trademark terms restrict it was not established. All eight Insta360Develop repositories have no licence (documented officially, GitHub API, for example [Insta360_OSC](https://github.com/Insta360Develop/Insta360_OSC)), so ImageThat should implement the protocol from its description and not copy sample code or doc text.

**The reverse-engineered route carries the real risk.** Insta360's consumer agreements bar reverse engineering (documented officially, excerpt only, [User Service Agreement](https://faq.insta360.com/documents/nano/User_Service_Agreement)). The interoperability carve-outs in [17 U.S.C. § 1201(f)](https://www.law.cornell.edu/uscode/text/17/1201) and [EU Directive 2009/24/EC Art. 6](https://eur-lex.europa.eu/legal-content/EN/TXT/HTML/?uri=CELEX:32009L0024) both depend on the information not being readily available, and a documented OSC API weakens that argument for X-series cameras. Protobuf schemas extracted from Insta360's app binary are the riskiest item to ship. No takedown against an Insta360 community project was found (community-reported), which is weak comfort because the projects are small. The `insta360` Python package and RigacciOrg's code are GPL-3.0, so neither should be copied into ImageThat unless its licence allows that. Avoid implying endorsement when naming the brand.

## 3. Platform fit: joining the camera takes the Mac offline

The target is the macOS app only. **While on the X5's Wi-Fi, the Wi-Fi-only Mac had no default route** (verified on device). This settles the design: a local copy runs fine, and anything needing the internet stops, including copies into Drive vaults and remote vaults, because `copyFile` accepts those destinations and they would have no path. The first version should accept local vaults only. Behaviour with Ethernet or a second interface was not tested. Community reports disagree on it, with one case of a no-internet Wi-Fi capturing traffic even with Ethernet ranked first ([Apple forum 720532](https://developer.apple.com/forums/thread/720532), community-reported) and Apple documenting only service order ([Apple guide](https://support.apple.com/guide/mac-help/change-order-network-services-mac-mchlp2711/mac), documented officially, excerpt only). Treat "stay online" as a bonus. The sequence is copy, leave the camera network, then sync.

Let the user join the camera in the Wi-Fi menu, and have the app probe `192.168.42.1`. CoreWLAN's `associate` can prompt for an administrator password and, in practice, needs a scan result that depends on Location authorisation ([Apple docs](https://developer.apple.com/documentation/corewlan/cwinterface/associate(to:password:)), documented officially), which is a poor trade for one tap. A probe also avoids reading the SSID.

| macOS gate | Rule | State of ImageThat at 1650cbe | Action |
|---|---|---|---|
| Local Network privacy | Outgoing TCP to the subnet needs permission across all APIs, including those underlying Go (D, [TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)) | `NSLocalNetworkUsageDescription` absent from `Info.plist` | Add it, and retry the first request, because the first attempt can fail while the alert is showing (D) |
| Signing | TN3179 asks for an Apple-issued identity so the feature reliably tracks the app; ad hoc signing is called out as a challenge (D) | `Makefile` signs with a local identity or ad hoc | Test with the real build; use a Developer ID for release |
| ATS | Applies to URLSession, not to sockets or lower-level APIs (D, [Apple](https://developer.apple.com/documentation/security/preventing-insecure-network-connections)) | `NSAllowsLocalNetworking` already set | Nothing for a Go client, which uses its own sockets |
| Sandbox | Sandboxed apps need `network.client` (D) | Sandbox off, no entitlements file | Nothing |

**The device test does not prove the app can connect**, because command-line tools run from Terminal are exempt from Local Network privacy (documented officially, TN3179). Since `Retryable` in `core/xfer` treats any unlisted error as temporary, a denial appearing as "no route to host" would retry for minutes. A short `NWConnection` preflight gives a clear `.localNetworkDenied` signal first (documented officially, TN3179). A Go library loaded in the app's process should share the app's permission, which is an inference, and it avoids an unconfirmed macOS 27 helper-process regression ([forum 855251](https://developer.apple.com/forums/thread/855251), community-reported).

**Android and the web server.** Android is better placed than macOS: `WifiNetworkSpecifier` joins with user consent, though cleartext needs an opt-in and apps targeting Android 17 need `ACCESS_LOCAL_NETWORK` ([Android docs](https://developer.android.com/develop/connectivity/wifi/wifi-bootstrap), [permission](https://developer.android.com/privacy/local-network-permission), documented officially). A Go client in `core/` could serve it later. The web server would need the server machine itself on the camera's network, so it has little use here.

## 4. File formats: flat browsing is enough, and only the extension blocks playback

| File | What it is | Evidence |
|---|---|---|
| `.insv` on X5 | ISO MP4, **one file with two HEVC Main 8-bit `hvc1` tracks, 3840x3840 each, 24 fps**, AAC, Insta360 trailer | Verified on device, one short clip in one mode |
| `.lrv` on X5 | ISO MP4, one H.264 High track, 1664x832, 24 fps, AAC, same trailer | Verified on device |
| `.insp` | JPEG with both lenses side by side and a trailer | Community-reported ([X4](https://note.com/naru_jpn/n/n13a0973fb26e?hl=en), [X2](https://www.arj.no/2025/12/19/insta360-to-equirectangular/)); untested here |

**Conflict that matters.** The Media SDK README says material at 5.7K or above uses two files named `_00_` and `_10_`, except on X4, which read literally means X5 splits ([README](https://github.com/Insta360Develop/Desktop-MediaSDK-Cpp), documented officially). The X5 instead wrote one file with two tracks and listed no companion (verified on device), and that overrides the README for the mode tested. Other X5 modes and older models may still split, as an X3 forum report describes ([forum](https://forums.insta360.com/section/16/post/59878), community-reported), so grouping by timestamp and sequence number is still the right approach, and adding other models will need a two-file path.

**Playback.** AVFoundation refused the real extensions with error -11828. The same bytes through a symlink named `.mp4` opened, reported playable, and produced frames at 960x960 and 960x479 (verified on device). The extension is therefore the only blocker, and the trailer did no harm. The intended fix is an `AVAssetResourceLoader` that declares MP4, though that exact route was not tested. `EncryptedResourceLoader` currently derives its type from the file extension, so it needs an explicit mapping for these two, or `.insv` will fall through to generic data. Symlinks suit only a plain local folder and must never be used for vault content. Adding `insv`, `lrv` and `insp` to `SupportedFormats` affects every source, so vault, folder and camera playback paths all need the mapping.

**Thumbnails.** Camera thumbnails came back as empty strings for all video entries at `maxThumbSize: 640` (verified on device), so the design cannot use the OSC thumbnail for video. Take a frame from the `.lrv` over Range. A cheaper option is the JPEG preview at the end of the file, record 0x200 in the trailer ([ExifTool source](https://raw.githubusercontent.com/exiftool/exiftool/master/lib/Image/ExifTool/QuickTimeStream.pl), community-reported), which the X5 trailer magic makes plausible but which was not checked on these files. Decoding a frame over Wi-Fi was not tested either. Keep a placeholder for modes with no proxy, such as X2 timelapse ([Subetha](https://subethasoftware.com/2022/04/06/insta360-one-x2-filenames-and-extensions/), community-reported).

**Flat is enough for a first version.** A plain player on the `.insv` appears to show one lens, judging by the square frame, and the frame content was not examined. The `.lrv` is the better browsing source: one track, H.264, and side by side on an X4 ([community report](https://note.com/naru_jpn/n/n13a0973fb26e?hl=en)). Show one tile per recording, play the proxy when browsing, and copy both files. Copy byte-for-byte and keep the names, because the trailer is located from the end of the file ([ExifTool source](https://raw.githubusercontent.com/exiftool/exiftool/master/lib/Image/ExifTool/QuickTimeStream.pl), community-reported) and Studio matches files by name ([forum](https://forums.insta360.com/section/16/post/59878), community-reported).

| Stitching level | What it takes | Result |
|---|---|---|
| Flat | Formats work only | Enough to recognise a shot |
| Rough 360 | Metal shader with a fixed lens model, two-track composition, cross-fade; a moderate graphics project (my estimate) | Visible seam, no stabilisation. FOV known only for X2, about 204 degrees ([arj.no](https://www.arj.no/2025/12/19/insta360-to-equirectangular/), community-reported) |
| Calibrated | Read lens parameters from the undocumented trailer | Better alignment, needs format reverse engineering |
| Vendor quality | Media SDK, Windows and Linux only, 3.x needs a discrete GPU ([docs](https://insta360develop.github.io/Insta360-Developer_Docs/en/x/desktop/guide/), documented officially) | Not available on a Mac; export through Insta360 Studio |

Do not trust dates from the camera: the X5's clock read 2018 (verified on device).

## 5. Reliability and speed: resume works, but the two-minute drop is unresolved

| Measure on the X5 (verified on device) | Result |
|---|---|
| Full copy, 830 MB | 24.85 s, 33.39 MB/s, steady |
| 30 s samples of a 5.3 GB file | 16.94 MB/s and 26.31 MB/s in two runs, both with stalls near 8 to 9 MB/s |
| Small samples | 17.77 and 6.24 MB/s |
| Range | 206 with correct `Content-Range`; past end gives 416 |
| `HEAD` | `Accept-Ranges`, `Content-Length`, `Last-Modified`, `ETag` |
| Resume | First 8 MB, dropped, waited 2 s, resumed; the joined 16 MB matched by SHA-256 |
| Suffix range, `bytes=-78` | Ignored, returns 200 and the whole file |
| `If-Range` with a wrong ETag | Ignored, still 206 |
| Three concurrent Range requests | All 206 |

The top of that range matches Insta360's 31 MB/s figure for the X5 (documented officially, excerpt only, [X5 Wi-Fi FAQ](https://onlinemanual.insta360.com/x5/en-us/faq/specs/wifi)). The cause of the spread was not isolated. At these rates 5.3 GB takes 2.7 to 5.2 minutes, and an hour of X5 8K at an estimated 1.2 to 1.35 GB/min takes about 36 to 80 minutes, so long copies are the normal case. The client must use explicit `start-end` ranges and compare ETag and size itself. Copy one file at a time, as Insta360 advises in its SDK context ([Android docs](https://github.com/Insta360Develop/Insta360-Developer_Docs/blob/HEAD/docs/en/sdk/x-ace-go/android/camera-integration.md), documented officially), despite the concurrency passing.

**The drop.** The camera stopped answering between 91 and 181 s after a completed transfer in run 1, and at about 120 s in runs 2 and 3, staying unreachable 30 s later in run 2. Polling `/osc/state` every 20 s did not prevent it in runs 2 and 3 (verified on device). The camera had been up for only 135 s and 63 s when runs 1 and 3 began (run 2 was not captured), so the drop follows the last transfer more closely than a fixed time since boot.

**What the drop is, is unproven.** The tester reports that the camera completely shuts down and restarts by itself. The probe never observed the camera go down and come back, so this is an observation and not a measurement. The short uptimes show only a recent boot, which could equally be the tester switching it on. If it is a restart, a simple auto power-off timer would not explain it, because that would leave the camera off. A firmware crash or a low-battery reset would fit, and the low battery in every run is a possible confound. Whether the probe's own requests trigger it is unknown. Insta360 documents a two-minute inactivity drop for X3 and X4 in Auto Wi-Fi mode unless connected to its app, and it does not document it for X5 ([X4 connect page](https://onlinemanual.insta360.com/x4/en-us/operating-tutorials/connect/connect-app), documented officially). An inactivity timer that a file transfer resets and a status poll does not would also fit the timing, but 30-second transfers cannot prove that.

One encouraging result: a file read before and after the drop kept the same ETag and the same SHA-256 for its first 16 MB (verified on device, runs 2 and 3), so a resume across the drop has a stable identity to check against. Resuming across a drop was not itself tested.

**What `core/xfer` does and does not give you.** `xfer.Reader` retries from the last delivered byte with backoff for about five minutes, and progress resets the count, so it handles repeated short drops. Three limits matter here:

| Limit in the current code | Consequence | Fix |
|---|---|---|
| The partial ciphertext lives in a temp file and is abandoned on failure | An outage beyond about five minutes, or an app quit, restarts **that file** from byte 0. Files already landed are skipped by `checkDestination` | A longer `Attempts` for camera copies, with a "waiting for camera" state |
| `reopen` compares size only | A swapped file of equal size would go undetected | The camera `Opener` compares ETag and returns `ErrSourceChanged` |
| A vanished camera produces silence, not a reset (run 1 needed a 20 s timeout) | A read could hang | The camera `Source` sets a read deadline; deadlines are already retryable |

If the camera drops and does not return alone, retrying cannot help, since someone must wake it and rejoin the network. Reconnection is the behaviour to measure.

**USB compares well for this use.** The Mac stays online, and no Local Network, ATS or routing issue applies. X4 and X5 are USB 3.0 and mount as a drive with `DCIM/Camera01` in File Transfer mode ([PC guide](https://onlinemanual.insta360.com/x6/en-us/operating-tutorials/connect/pc), documented officially). The quoted X4 Air figure of 89 MB/s read could not be re-opened (excerpt only), and an X4 reviewer reports 70 to 80 MB/s ([review](https://thetechnologyman.com/should-you-buy-a-360-camera-insta360-x4-review-after-6-months), community-reported, excerpt only). USB was not tested on the X5 or on a Mac in this work. On X2, X3 and ONE X, USB 2.0 offers no assured speed gain. **In code, USB needs almost nothing new**: `FolderSource` and the `.file(URL)` engine path already copy into a vault with retry, so the formats work alone delivers it. Wi-Fi's advantage is convenience, with no cable or mode switch.

**USB measured on the X5, 2026-11-13 (verified on device).** In File Transfer mode the camera mounted as an exFAT drive, `Insta360 X5`, with the recordings in `DCIM/Camera01`. A full read of the 5,301,522,771-byte `VID_20181001_222229_00_004.insv` took 303 s, which is 16.7 MB/s, no faster than Wi-Fi. The link had negotiated 480 Mb/s (USB 2.0), so the cable or port set that figure and it says nothing about the camera's USB 3.0 speed; repeat with a USB 3 cable. The file's SHA-256 is `6f984b985b5d91656af1cfe698a0eaf2abb7362404b2fa8ce46c1d8868e775cd`, the reference for the Wi-Fi test below. ImageThat's Go folder source listed all 11 files as video with type `video/mp4` once the extensions were added. Thumbnails and playback in the app were not confirmed.

**Android USB mode on the X5, 2026-11-13 (verified on device).** In the camera's Android mode the X5 enumerated as `2e1a:0002`, device class 255 (vendor-specific), `bcdUSB` 2.00, one configuration, at 480 Mb/s. macOS bound no driver to it, mounted no drive and created no network interface, so OSC and plain HTTP are not reachable over the cable in this mode. Within about a minute, with nothing talking to it, the camera was back on the bus as `070a:4027` (mass storage) with no disk presented; whether the camera reverted or the mode was changed by hand was not observed. Its interfaces and endpoints were not read, which needs libusb. This is the mode Insta360's desktop SDK uses (documented officially, [Desktop CameraSDK](https://github.com/Insta360Develop/Desktop-CameraSDK-Cpp)), and one ONE R project reports it carries the port 6666 protocol over a vendor bulk interface ([insta360-usb-native](https://github.com/kashmir2003/insta360-usb-native), community-reported, live preview only). Using it means a reverse-engineered protocol, so File Transfer mode stays the USB route.

**Bluetooth on the X5, 2026-11-13 (verified on device).** The Mac saw the camera advertising over Bluetooth LE as `X5 3SE4WG` (the end of its serial number), connectable, with service `BE80`. A connection needed no pairing and listed three characteristics: `BE81` (read, write), `BE82` (notify) and `BE83` (read). Nothing was written to the camera. The layout matches community remote-control projects for other models ([insta360_remote_controller](https://github.com/wilds/insta360_remote_controller), community-reported), and one X5 project reports start, stop, photo and status working over it with a framing that differs from the X3 and X4, and no remote wake ([insta360-x5-toolkit](https://github.com/soul667/insta360-x5-toolkit), community-reported, two cameras). Bluetooth carries control only; no project moves files over it. The command protocol is unpublished, so using it is the same reverse-engineered route as port 6666.

## 6. Fit with ImageThat: a Go client under a read-only `MediaSource`

**Layer.** Put the protocol in a new Go package in `core/`, because resume depends on it. `AppState.copyFile` uses the Go engine only for `EngineCopySource` cases, currently `.file` and `.vault`. A Swift-only source would fall through to `TransferRetry` and resend whole files, which is the worst outcome on a link that can drop at two minutes. A Go client also leaves the door open for Android later. Keep the Swift layer thin.

| `MediaSource` member | Camera mapping |
|---|---|
| `rootDisplayName`, `currentPath` | Model from `/osc/info`; empty path |
| `source(at:)`, `listSubdirectories()` | Flat: self, and none |
| `listMedia()` | `camera.listFiles`, one request at a time, pages of at most 20 ([community advice](https://insta360-avilabss-2be4046f6b411be91a79d4873fe269273ce49e8478438.gitlab.io/api-reference/osc-module/)), grouped into recordings |
| `loadThumbnail(for:size:)` | Frame from the `.lrv` over Range, held in the in-memory `ThumbnailCache` |
| `loadImage(for:)` | Range fetch into memory; `.insp` untested |
| `createPlayerItem(for:)` | Custom-scheme `AVAssetResourceLoader` declaring MP4, patterned on `RemoteVaultSource` and `EncryptedResourceLoader` |
| `fileSize(for:)` | `size` from the listing, confirmed by `HEAD` |
| `readChunks(for:chunkSize:)` | Ranged read, kept for protocol conformance |

`WritableMediaSource` is unnecessary unless deleting from the camera is wanted. A new `SidebarItem` with a URL scheme follows the `RemoteLocation` pattern, `EngineCopySource` gains a camera case, and `TransferCenter` runs the batch unchanged. The Go `Source` is a natural fit: `ReadAt` over Range, `Size()` from `HEAD`. Hold one long ranged response and reopen only on a non-sequential offset, because a request per 1 MiB chunk would add needless overhead on a slow embedded server. Map HTTP 4xx to `xfer.ErrRefused`.

**Plaintext handling.** Decrypted vault content stays off disk as the project requires, and that rule is unaffected, since camera files are plaintext before they reach a vault. Treat them with the same care anyway. Bytes flow from the HTTP response straight into `Session.CopyIn`, which encrypts as it streams to a ciphertext temp file and renames it only when complete, so no plaintext spool or partial file exists on the Mac. Resume needs only a byte offset, not saved bytes. Keep camera thumbnails in memory and out of the on-disk thumbnail cache in `core/cache`, and if URLSession is used anywhere for the camera, disable its URL cache. Three residual exposures are worth stating in the UI or docs. The originals remain in plaintext on the camera's card until the user removes them. The transfer is cleartext HTTP protected only by the camera's Wi-Fi password, with no further authentication needed (verified on device). The X5's password is per-camera random (documented officially), which helps. Deletion after a verified copy is a sensible later feature through documented `camera.delete`, which remains untested.

**Smallest useful first version**, X5 only: the user joins the camera manually, ImageThat detects it, shows a flat grid of recordings with proxy thumbnails, plays the proxy, and copies selected recordings (both files) serially into a local vault with resume across short drops. It excludes photos until tested, delete, stitching, camera control, automatic Wi-Fi joining, other models and non-local destinations.

| Work (my estimate, one developer) | Days |
|---|---|
| Formats: `SupportedFormats`, MP4 type mapping across playback paths, thumbnails | 2 to 3 |
| Go client: info, listing and paging, ranged `Source`, ETag check, tests against a fake server | 3 to 4 |
| Bridge, `EngineCopySource` case, `CameraSource` | 3 to 5 |
| Sidebar, connection flow, Local Network preflight, waiting and recovery UI | 3 to 4 |
| On-device testing and hardening | 3 to 5 |
| **Total** | **About 3 to 4 weeks** |

## GoPro: a cleaner contract with a different unknown

Nothing here was tested on a device. GoPro's Open GoPro API is free, needs no application, and documents the media surface for 10 current models, which is a better paper position than Insta360's. Its weak points are the need for BLE, undocumented Range, and reported instability under sustained use.

| | Insta360 (X5 unless noted) | GoPro (Open GoPro, HERO9 and later) |
|---|---|---|
| Evidence | Device test on one X5 | **Documents and community only** |
| Terms | OSC public; SDK agreement unread | "Free to use", "No application needed" (D, [GoPro](https://gopro.com/en/us/info/open-gopro)); SDKs MIT, repo root has no MIT text (D) |
| Address | `192.168.42.1:80` (V) | `10.5.5.9:8080` (D, [OpenAPI](https://gopro.github.io/OpenGoPro/http/openapi.json)) |
| Turning on Wi-Fi | Join the camera's network (V) | BLE required in practice to enable the AP (D, [FAQ](https://gopro.github.io/OpenGoPro/docs/faq)); Mac reconnection needs the pairing screen on HERO13 and MISSION 1 (C, [#597](https://github.com/gopro/OpenGoPro/issues/597), [#914](https://github.com/gopro/OpenGoPro/issues/914)) |
| Mac stays online | No default route on the camera (V) | Same AP limit expected; COHN joins the home network on MISSION 1, MISSION 1 Pro, MAX 2, HERO13, HERO12 (D); media over COHN implied by SDK code only |
| Listing | `camera.listFiles` (V) | `/gopro/media/list`, values as strings (D); no pagination documented |
| Thumbnails | Empty for video (V) | `/gopro/media/thumbnail`, photo screennails, `.THM` (D) |
| Proxy | `.lrv` (V) | `.LRV` beside each MP4 (D) |
| Download | `fileUrl` (V) | `/videos/DCIM/...` (D) |
| **Range and resume** | **Works (V)** | **Unknown: only a 200 is documented, and GoPro's SDK uses a plain GET (D)** |
| Keep-alive | None known; polling failed (V) | `/gopro/camera/keep_alive` every 3 s (D); whether a download resets the timers is undocumented |
| Delete | `camera.delete` (D), untested | Documented per file and per group (D) |
| Speed | 17 to 33 MB/s (V) | No published figure; USB 11 to 30 MB/s on HERO9 and HERO10 (C, [#399](https://github.com/gopro/OpenGoPro/discussions/399)) |
| Normal video | `.insv` needs an MP4 override (V) | Standard MP4 passes the filter; AVFoundation likely fine, untested |
| 360 video | Dual fisheye, flat view usable | `.360` is EAC in two tracks (C); needs reprojection, so copy-only with `.LRV` preview |
| Long recordings | One file seen in the 0.54 s test (V); segmenting unknown | Chapters about 4 or 12 GB, an 11.5 GB file seen (D, C), each a separate list entry |
| Raw | DNG on some models (D) | `.GPR` VC-5, likely undecodable by ImageIO; use the paired JPG |
| Stability | One 830 MB full copy (V) | Maintainer: "not currently robustly tested" for continuous operation (C, [#685](https://github.com/gopro/OpenGoPro/issues/685)) |

Conflicts worth noting: GoPro's API text says files stop at 4 GB, while a real listing shows 11.5 GB ([#887](https://github.com/gopro/OpenGoPro/issues/887), community-reported), and its marketing page lists fewer models than the developer site.

| GoPro model | Open GoPro | COHN | Wired USB API |
|---|---|---|---|
| MISSION 1, MISSION 1 Pro, MAX 2, HERO13, HERO12 | Yes (D) | Yes (D) | Yes (D) |
| LIT HERO | Yes (D) | No (D) | Listed, but needs RNDIS on Windows (D); Mac doubtful (my inference) |
| HERO11, HERO11 Mini, HERO10 | Yes (D) | No (D) | Yes (D) |
| HERO9 | Yes, firmware 1.70 or later (D) | No (D) | Endpoint not listed (D); downloads reported working (C) |
| Original MAX, HERO 2024 | Not listed; HERO 2024 unsupported (C, [#617](https://github.com/gopro/OpenGoPro/issues/617)) | No | No |

**How it would fit.** A second Go client beside the Insta360 one, reusing `MediaSource`, `xfer` and the vault path, with chapter grouping and a 3-second keep-alive timer. The first step is a Range probe per model: `HEAD`, then a small and a mid-file ranged GET. Without Range, `ReadAt` cannot resume and copies restart per file, which is costly with 12 GB chapters. BLE adds a Mac-specific pairing flow that the Insta360 route does not need. Do not build a shared camera abstraction until the second backend exists.

## Recommendation

**Build the narrower version, in this order.** Use OSC and plain HTTP, Insta360 first, with no SDK and no reverse-engineered protocol; list through `camera.listFiles`; copy into a vault with HTTP Range through `core/xfer`; present `.insv` and `.lrv` as MP4; browse flat; and treat the two-minute drop as the main risk. Three additions: ship the formats work first, because it makes USB copies work almost for free; restrict the first version to local vaults; and extend the retry window, because today's five-minute limit restarts a file after a longer outage.

**Two untested items could change this:** why the camera drops and whether it really restarts, and whether an active multi-minute download keeps the X5 connected. No product code is needed to settle them; extend the existing probe. Use the camera on external power with a healthy battery, take a file large enough to outlast the window even at 33 MB/s (5.3 GB is the minimum, 8 GB or more is better), and first get a reference SHA-256 through USB or a card reader, which also tests the USB route.

| Step | Procedure | Pass |
|---|---|---|
| 0a. Control | Camera on, Wi-Fi on, nothing connected, watched for 5 minutes | Stays up. If it restarts, the cause is the camera and not the client |
| 0b. Restart proof | Log `uptime` from `/osc/info` every 2 s, with and without a transfer | An uptime that falls back to a low number after a gap proves a restart and times it |
| A. Full copy | One single-stream copy of the whole file, no other requests, logging bytes per second | Runs well past the 2-minute mark to completion; SHA-256 matches the reference |
| B. Resume | Repeat; after at least 3 minutes, deliberately drop the connection; compare `HEAD` ETag and size; resume with an explicit `start-end` Range | Joined file matches the reference |
| C. Gap | Repeat B with waits of 90 s and 150 s, touching nothing on the camera | Records whether the camera returns unaided |
| D. Only if A fails | Repeat A with Auto Power Off at Never, and with any non-Auto Wi-Fi setting the camera offers | Identifies a setting that holds the link |

| Outcome | Decision |
|---|---|
| The camera restarts under normal client traffic, even on good power | Do not ship Wi-Fi copying on this firmware; make USB the copy route and consider reporting it to Insta360 |
| A and B pass | Build as recommended |
| A fails, D passes | Build, with a required camera setup step |
| A and D fail | Limit Wi-Fi to browsing and small files, and make USB the copy route. Holding port 6666 open with its sync and keep-alive frames is the only lever left; it needs no extracted schema but is a reverse-engineered route with no X5 evidence, so it would be a separate decision |

Three smaller checks shape scope but not the decision, and all belong in the same session: paging past 20 entries, since community advice says `startPosition` may be ignored with `fileType: all`; a real photo through listing and ImageIO; and the signed ImageThat build connecting under Local Network privacy, which the Terminal probe could not show.

USB is the better route for bulk archiving on X4 and X5, and Wi-Fi is the better route for browsing and picking a few clips without a cable. Offer both. GoPro follows only after the Insta360 source has shipped and a device probe confirms Range.
