import CLibGocryptfs
import Foundation

// MARK: - Models (the JSON of the Camera exports)

/// Bluetooth identifiers from Go. The app holds no camera constants.
public struct CameraLinkSpec: Decodable, Sendable, Equatable {
    public let namePrefix: String
    public let service: String
    public let write: String
    public let notify: String
    public let batteryService: String
    public let batteryLevel: String
}

/// One camera. `battery` and `freeBytes` are -1 when unknown.
public struct CameraStatus: Decodable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let bluetooth: Bool
    public let wifi: Bool
    public let recording: Bool
    public let recordingSince: Date?
    public let battery: Int
    public let freeBytes: Int64
    public let lastFile: String
    public let error: String

    private enum CodingKeys: String, CodingKey {
        case id, name, bluetooth, wifi, recording, recordingSince, battery, freeBytes, lastFile, error
    }

    public init(id: String, name: String, bluetooth: Bool, wifi: Bool, recording: Bool, recordingSince: Date?,
                battery: Int, freeBytes: Int64, lastFile: String, error: String) {
        self.id = id
        self.name = name
        self.bluetooth = bluetooth
        self.wifi = wifi
        self.recording = recording
        self.recordingSince = recordingSince
        self.battery = battery
        self.freeBytes = freeBytes
        self.lastFile = lastFile
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        bluetooth = try c.decode(Bool.self, forKey: .bluetooth)
        wifi = try c.decode(Bool.self, forKey: .wifi)
        recording = try c.decode(Bool.self, forKey: .recording)
        recordingSince = Self.goTime(try c.decode(String.self, forKey: .recordingSince))
        battery = try c.decode(Int.self, forKey: .battery)
        freeBytes = try c.decode(Int64.self, forKey: .freeBytes)
        lastFile = try c.decode(String.self, forKey: .lastFile)
        error = try c.decode(String.self, forKey: .error)
    }

    /// Go's time, or nil for its zero time.
    static func goTime(_ text: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = withFraction.date(from: text) ?? ISO8601DateFormatter().date(from: text),
              date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }
}

/// One option the camera panel offers.
public struct CameraSetting: Decodable, Hashable, Sendable, Identifiable {
    public let key: String
    public let label: String
    public let value: String
    public let choices: [String]?
    public let needsWiFi: Bool
    public var id: String { key }

    public init(key: String, label: String, value: String, choices: [String]?, needsWiFi: Bool) {
        self.key = key
        self.label = label
        self.value = value
        self.choices = choices
        self.needsWiFi = needsWiFi
    }
}

private struct CameraEvent: Decodable {
    let kind: String
    let id: String
}

private struct CameraResult<Value: Decodable>: Decodable {
    let ok: Value?
    let error: String?
}

// MARK: - Bridge

/// The Camera exports of libgocryptfs, typed, plus the Bluetooth link that
/// feeds them. `cameras` and `bluetoothProblem` change on the main thread.
public final class CameraBridge: ObservableObject, @unchecked Sendable {
    public static let shared = CameraBridge(central: CoreBluetoothCentral())
    /// Seconds a Bluetooth connection may take before it is given up and the
    /// camera is tried again when next seen.
    nonisolated(unsafe) public static var connectTimeout: TimeInterval = 15

    @Published public private(set) var cameras: [CameraStatus] = []
    @Published public private(set) var bluetoothProblem: String?
    /// Bluetooth control as switched in Settings.
    @Published public private(set) var bluetoothOn = false

    private let central: CameraCentral
    private var link: CameraLink?
    /// Serial: attach, deliver and detach reach Go in the order they happened.
    private let linkCalls = DispatchQueue(label: "com.imagethat.camera.link")
    /// Commands can wait seconds for the camera, so they run side by side.
    private let calls = DispatchQueue(label: "com.imagethat.camera.calls", attributes: .concurrent)
    private let publishing = DispatchQueue(label: "com.imagethat.camera.publish")

    public init(central: CameraCentral) {
        self.central = central
    }

    /// Starts the camera list in Go and the Bluetooth link. Call once.
    public func start(bluetooth: Bool) throws {
        let rc = CameraInit(Self.host(for: self), bluetooth ? 1 : 0)
        guard rc == 0 else { throw SourceError(code: "", message: "camera: CameraInit returned \(rc)") }
        let spec: CameraLinkSpec = try Self.decode(CLibGocryptfs.CameraLinkSpec())
        let link = CameraLink(central: central, spec: spec, enabled: bluetooth)
        link.bridge = self
        self.link = link
        central.delegate = link
        DispatchQueue.main.async { self.bluetoothOn = bluetooth }
        // Bluetooth control off: the radio is never started, so macOS never asks.
        if bluetooth { central.activate() }
    }

    // MARK: Link → Go

    func attach(name: String, link handle: Int64) {
        linkCalls.async { [self] in
            do {
                let _: String = try Self.decode(CameraAttach(name, handle))
            } catch {
                link?.close(handle: handle)
            }
            refresh()
        }
    }

    func deliver(id: String, char: String, data: Data) {
        linkCalls.async {
            data.withUnsafeBytes { CameraDeliver(id, char, $0.baseAddress, Int64(data.count)) }
        }
    }

    func detached(id: String, reason: String) {
        linkCalls.async { [self] in
            CameraDetached(id, reason)
            refresh()
        }
    }

    func radioChanged(_ state: CameraRadioState, enabled: Bool) {
        let problem: String?
        switch enabled ? state : .unknown {
        case .unauthorized: problem = "Allow Bluetooth for ImageThat in System Settings to control your camera."
        case .poweredOff: problem = "Turn on Bluetooth to control your camera."
        case .unsupported: problem = "This Mac has no Bluetooth."
        case .poweredOn, .unknown: problem = nil
        }
        DispatchQueue.main.async { self.bluetoothProblem = problem }
    }

    /// Go's emit callback: an event on any thread.
    func emitted(_ json: String) {
        guard let event = try? JSONDecoder().decode(CameraEvent.self, from: Data(json.utf8)),
              event.kind == "status" else { return }
        refresh()
    }

    private func refresh() {
        publishing.async { [self] in
            guard let list: [CameraStatus] = try? Self.decode(CameraList()) else { return }
            let sorted = list.sorted { $0.name < $1.name }
            DispatchQueue.main.async { self.cameras = sorted }
        }
    }

    // MARK: Controls

    /// "photo", "start" or "stop".
    public func shutter(_ id: String, _ action: String) async throws {
        try await check { CameraShutter(id, action) }
        refresh()
    }

    public func settings(_ id: String) async throws -> [CameraSetting] {
        defer { refresh() }
        return try await run { try Self.decode(CameraSettings(id)) }
    }

    public func set(_ id: String, key: String, value: String) async throws {
        try await check { CameraSet(id, key, value) }
    }

    public func wifiOn(_ id: String) async throws {
        try await check { CameraWiFiOn(id) }
    }

    public func startPreview(_ id: String) async throws {
        try await check { CameraPreviewStart(id) }
    }

    public func stopPreview(_ id: String) {
        calls.async { CameraPreviewStop(id) }
    }

    /// The latest preview JPEG, or nil. Quick: Go keeps only the last frame.
    public func previewFrame(_ id: String) -> Data? {
        let r = CameraPreviewFrame(id)
        defer { GocryptfsFreeDecryptResult(r) }
        guard r.error == nil, let data = r.data, r.size > 0 else { return nil }
        return Data(bytes: data, count: Int(r.size))
    }

    /// Bluetooth control on or off. Off disconnects every camera.
    public func setBluetooth(_ on: Bool) {
        DispatchQueue.main.async { self.bluetoothOn = on }
        link?.setEnabled(on)
        linkCalls.async { [self] in
            CameraSetBluetooth(on ? 1 : 0)
            refresh()
        }
    }

    /// Checks the camera's Wi-Fi every few seconds while on, so a join or a
    /// camera reachable only on Wi-Fi shows up without a command.
    public func watchWiFi(_ on: Bool) {
        calls.async { CameraWatchWiFi(on ? 1 : 0) }
    }

    // MARK: Plumbing

    private func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            calls.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    private func check(_ work: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?) async throws {
        let _: Bool = try await run { try Self.decode(work()) }
    }

    private static func decode<Value: Decodable>(_ raw: UnsafeMutablePointer<CChar>?) throws -> Value {
        guard let raw else { throw SourceError(code: "", message: "camera: no result") }
        defer { SourceFree(raw) }
        let result = try JSONDecoder().decode(CameraResult<Value>.self, from: Data(bytes: raw, count: strlen(raw)))
        if let error = result.error { throw SourceError(parsing: error) }
        guard let value = result.ok else { throw SourceError(code: "", message: "camera: empty result") }
        return value
    }

    /// The CameraHost Go calls back through. ctx is the bridge, retained for
    /// the life of the app; the link is found through it.
    private static func host(for bridge: CameraBridge) -> CameraHost {
        func linkOf(_ ctx: UnsafeMutableRawPointer?) -> CameraLink? {
            Unmanaged<CameraBridge>.fromOpaque(ctx!).takeUnretainedValue().link
        }
        return CameraHost(
            ctx: Unmanaged.passRetained(bridge).toOpaque(),
            write: { ctx, handle, chr, data, size in
                guard let link = linkOf(ctx) else { return strdup("camera link not started") }
                let bytes = data.map { Data(bytes: $0, count: Int(size)) } ?? Data()
                do {
                    try link.write(handle: handle, char: String(cString: chr!), data: bytes)
                    return nil
                } catch {
                    return strdup(error.localizedDescription)
                }
            },
            read: { ctx, handle, chr in
                guard let link = linkOf(ctx) else { return DecryptResult(failure: "camera link not started") }
                do {
                    return DecryptResult(bytes: try link.read(handle: handle, char: String(cString: chr!)))
                } catch {
                    return DecryptResult(failure: error.localizedDescription)
                }
            },
            close: { ctx, handle in
                linkOf(ctx)?.close(handle: handle)
            },
            emit: { ctx, json in
                Unmanaged<CameraBridge>.fromOpaque(ctx!).takeUnretainedValue().emitted(String(cString: json!))
            }
        )
    }
}
