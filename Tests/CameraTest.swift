import Foundation
import ImageThatCore

/// Camera control on the Mac: the Bluetooth link over a fake radio, with the
/// real Go camera list behind it.
enum CameraTest {
    typealias Check = (String, Bool, String) -> Void

    /// Stands in for CoreBluetooth. It answers every command frame with 200,
    /// as the X5 does, and records what was written.
    final class FakeCentral: CameraCentral, @unchecked Sendable {
        weak var delegate: CameraCentralDelegate?
        private let lock = NSLock()
        private var _scanning: String?
        private var _writes: [UUID: Data] = [:]
        private var _connects: [UUID] = []
        private var _activated = false
        var activated: Bool { lock.withLock { _activated } }
        func activate() { lock.withLock { _activated = true } }
        private var _disconnects: [UUID] = []
        var answer = true
        /// Serial, so replies go out whole and in order, as notifications do.
        private let replies = DispatchQueue(label: "fake.central.replies")

        var scanning: String? { lock.withLock { _scanning } }
        var connects: [UUID] { lock.withLock { _connects } }
        var disconnects: [UUID] { lock.withLock { _disconnects } }
        func written(_ p: UUID) -> Data { lock.withLock { _writes[p] ?? Data() } }

        func scan(service: String) { lock.withLock { _scanning = service } }
        func stopScan() { lock.withLock { _scanning = nil } }
        func connect(_ p: UUID, spec: CameraLinkSpec) {
            lock.withLock { _connects.append(p) }
        }
        func disconnect(_ p: UUID) {
            lock.withLock { _disconnects.append(p) }
            delegate?.disconnected(p, reason: "closed")
        }
        func write(_ p: UUID, char: String, data: Data) throws {
            let frame: Data? = lock.withLock {
                _writes[p, default: Data()].append(data)
                return Self.lastFrame(_writes[p]!)
            }
            // Reply to a complete command frame (type 4) with status 200.
            guard answer, let frame, frame.count >= 16, frame[4] == 4 else { return }
            var reply = frame
            reply[7] = 0xC8
            reply[8] = 0
            replies.async { [weak self] in self?.notify(p, reply) }
        }
        func read(_ p: UUID, char: String) throws -> Data {
            throw SourceError(code: "", message: "no battery service on macOS")
        }

        /// The frame the stream ends with, if the stream ends on a frame boundary.
        static func lastFrame(_ stream: Data) -> Data? {
            let bytes = [UInt8](stream)
            var start = 0
            var last: Data?
            while start + 4 <= bytes.count {
                let n = Int(bytes[start]) | Int(bytes[start + 1]) << 8 | Int(bytes[start + 2]) << 16
                guard n >= 5, start + n <= bytes.count else { return nil }
                last = Data(bytes[start..<start + n])
                start += n
            }
            return start == bytes.count ? last : nil
        }

        func setState(_ s: CameraRadioState) { delegate?.radioChanged(s) }
        func discover(_ p: UUID, _ name: String) { delegate?.discovered(p, name: name) }
        func ready(_ p: UUID, _ name: String) { delegate?.ready(p, name: name) }
        func notify(_ p: UUID, _ frame: Data) {
            var i = 0
            while i < frame.count {
                delegate?.received(p, char: "be82", data: frame.subdata(in: i..<min(i + 20, frame.count)))
                i += 20
            }
        }
    }

    static let syncFrame = Data([0x11, 0, 0, 0, 0x06, 0, 0] + Array("syNceNdinS".utf8))

    static func run(check rawCheck: Check) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { rawCheck(name, ok, detail) }
        print("\n--- Camera control ---")
        let central = FakeCentral()
        let bridge = CameraBridge(central: central)
        do {
            try bridge.start(bluetooth: false)
        } catch {
            check("CameraBridge starts", false, "\(error)")
            return
        }
        check("Bluetooth switched off never starts the radio", !central.activated)
        central.setState(.unauthorized)
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("Bluetooth switched off shows no Bluetooth problem", await eventually { bridge.bluetoothProblem == nil },
              "\(String(describing: bridge.bluetoothProblem))")
        check("Bluetooth switched off does not scan", central.scanning == nil)
        bridge.setBluetooth(true)
        check("switching Bluetooth on starts the radio", central.activated)

        central.setState(.poweredOn)
        check("scans for the camera service from Go's spec", central.scanning == "be80", "\(String(describing: central.scanning))")
        check("no Bluetooth problem when on", await eventually { bridge.bluetoothProblem == nil })

        // A connection that never completes is dropped and tried again.
        CameraBridge.connectTimeout = 0.2
        let stuck = UUID()
        central.discover(stuck, "X5 STUCK")
        check("a stuck connection is given up", await eventually { central.disconnects.contains(stuck) },
              "\(central.disconnects)")
        central.discover(stuck, "X5 STUCK")
        check("a stuck camera is tried again", central.connects.filter { $0 == stuck }.count == 2, "\(central.connects)")
        central.disconnect(stuck)
        CameraBridge.connectTimeout = 15

        let other = UUID()
        central.discover(other, "Headphones")
        let cam = UUID()
        central.discover(cam, "X5 3SE4WG")
        check("connects only to a name with the camera prefix", central.connects.filter { $0 != stuck } == [cam],
              "\(central.connects)")

        central.ready(cam, "X5 3SE4WG")
        check("attaching sends the handshake", await eventually { central.written(cam).starts(with: syncFrame) })
        check("the camera is listed on Bluetooth", await eventually {
            bridge.cameras.first?.id == "X5 3SE4WG" && bridge.cameras.first?.bluetooth == true
        }, "\(bridge.cameras)")

        do {
            try await bridge.shutter("X5 3SE4WG", "start")
            let start: [UInt8] = [0x04, 0, 0, 0x04, 0x00, 0x02]
            check("start writes START_CAPTURE", central.written(cam).range(of: Data(start)) != nil)
        } catch {
            check("start writes START_CAPTURE", false, "\(error)")
        }

        // The camera reports it stopped recording.
        central.notify(cam, Data(hex: "16000000040000102002ff8a43f40000080010003800"))
        check("a notification reaches Go and the status follows", await eventually {
            bridge.cameras.first?.recording == false
        }, "\(bridge.cameras)")
        central.notify(cam, Data(hex: "16000000040000102002ff8a43f40000081810003800"))
        check("recording shows from the camera's notification", await eventually {
            bridge.cameras.first?.recording == true && bridge.cameras.first?.recordingSince != nil
        }, "\(bridge.cameras)")

        do {
            try await bridge.shutter("X5 3SE4WG", "rewind")
            check("an unknown action is refused", false)
        } catch let e as SourceError {
            check("an unknown action is refused", e.code == "not_allowed", "\(e)")
        } catch {
            check("an unknown action is refused", false, "\(error)")
        }
        do {
            try await bridge.startPreview("X5 3SE4WG")
            check("preview needs the camera's Wi-Fi", false)
        } catch let e as SourceError {
            check("preview needs the camera's Wi-Fi", e.code == "wifi_not_joined", "\(e)")
        } catch {
            check("preview needs the camera's Wi-Fi", false, "\(error)")
        }

        bridge.setBluetooth(false)
        check("Bluetooth off stops scanning", central.scanning == nil)
        check("Bluetooth off disconnects the camera", central.disconnects.contains(cam), "\(central.disconnects)")
        check("Bluetooth off shows the camera as not on Bluetooth", await eventually {
            bridge.cameras.first?.bluetooth == false
        }, "\(bridge.cameras)")
        central.discover(UUID(), "X5 OTHER")
        check("Bluetooth off connects to nothing", central.connects.filter { $0 != stuck } == [cam])
        bridge.setBluetooth(true)
        check("Bluetooth on scans again", central.scanning == "be80")

        for (state, text) in [(CameraRadioState.unauthorized, "Allow Bluetooth"), (.poweredOff, "Turn on Bluetooth")] {
            central.stopScan()
            central.setState(state)
            check("radio \(state): explains", await eventually { bridge.bluetoothProblem?.contains(text) == true },
                  "\(String(describing: bridge.bluetoothProblem))")
            check("radio \(state): does not scan", central.scanning == nil)
        }
        central.setState(.poweredOn)
    }

    static func status(recording: Bool = false, since: Date? = nil, battery: Int = -1, wifi: Bool = false,
                       bluetooth: Bool = true) -> CameraStatus {
        CameraStatus(id: "X5 3SE4WG", name: "X5 3SE4WG", bluetooth: bluetooth, wifi: wifi, recording: recording,
                     recordingSince: since, battery: battery, freeBytes: -1, lastFile: "", error: "")
    }

    /// The camera panel's logic, without views.
    static func runPanel(check rawCheck: Check) {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { rawCheck(name, ok, detail) }
        print("\n--- Camera panel ---")
        let now = Date()
        check("unknown battery shows a dash", CameraPanelModel(camera: status()).batteryText == "—")
        check("no problem line when all is well", CameraPanelModel(camera: status()).problemText == nil)
        let failed = CameraStatus(id: "X5 3SE4WG", name: "X5 3SE4WG", bluetooth: true, wifi: true, recording: false,
                                  recordingSince: nil, battery: -1, freeBytes: -1, lastFile: "",
                                  error: "Live preview stopped: the stream ended")
        check("the camera's own problem is shown", CameraPanelModel(camera: failed).problemText
              == "Live preview stopped: the stream ended")
        check("battery shows a percentage", CameraPanelModel(camera: status(battery: 57)).batteryText == "57%")
        let rec = CameraPanelModel(camera: status(recording: true, since: now.addingTimeInterval(-42)))
        check("recording shows elapsed time", rec.elapsedText(now: now) == "0:42", rec.elapsedText(now: now) ?? "nil")
        let long = CameraPanelModel(camera: status(recording: true, since: now.addingTimeInterval(-3723)))
        check("long recordings show hours", long.elapsedText(now: now) == "1:02:03", long.elapsedText(now: now) ?? "nil")
        check("no elapsed time when idle", CameraPanelModel(camera: status()).elapsedText(now: now) == nil)
        check("the shutter reads Stop while recording", rec.recordTitle == "Stop")
        check("the shutter reads Record when idle", CameraPanelModel(camera: status()).recordTitle == "Record")
        let off = CameraPanelModel(camera: status(bluetooth: false))
        check("no route disables recording", !off.canRecord && off.recordHint == "Not connected", off.recordHint ?? "nil")
        check("Bluetooth enables recording", CameraPanelModel(camera: status()).canRecord)
        let setting = CameraSetting(key: "captureMode", label: "Mode", value: "", choices: nil, needsWiFi: true)
        check("a Wi-Fi setting is disabled without Wi-Fi",
              CameraPanelModel(camera: status()).settingHint(setting) == "Join the camera's Wi-Fi to change this")
        check("a Wi-Fi setting is enabled on Wi-Fi", CameraPanelModel(camera: status(wifi: true)).settingHint(setting) == nil)
        check("photo needs Wi-Fi", !CameraPanelModel(camera: status()).canPhoto
              && CameraPanelModel(camera: status()).photoHint == "Join the camera's Wi-Fi to take a photo")
        check("the preview notice", CameraPanelModel.previewNotice
              == "Your Mac will leave the internet while it is on the camera's Wi-Fi.")
        let joinError = SourceError(code: "wifi_not_joined", message: "insta360: join the camera's Wi-Fi")
        check("wifi_not_joined names the network", CameraPanelModel(camera: status()).message(for: joinError)
              == "Join the Wi-Fi network named X5 3SE4WG.OSC on your Mac")
        check("busy is a known code", SourceError(parsing: "busy: insta360: still answering").code == "busy")
        check("busy reads in plain words", CameraPanelModel(camera: status()).message(for: SourceError(code: "busy", message: ""))
              == "The camera is still answering the last press.")
        let other = SourceError(code: "timeout", message: "insta360: no reply from the camera")
        check("other errors read as the camera said", CameraPanelModel(camera: status()).message(for: other)
              == "The camera did not answer.", CameraPanelModel(camera: status()).message(for: other))
    }

    @MainActor
    static func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }
}

extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            bytes.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        self.init(bytes)
    }
}
