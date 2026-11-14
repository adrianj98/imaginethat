import CoreBluetooth
import Foundation

/// The Bluetooth radio's state, as the camera link needs it.
public enum CameraRadioState: Sendable {
    case unknown, poweredOn, poweredOff, unauthorized, unsupported
}

/// What a Bluetooth central tells the camera link. Calls arrive on any thread.
public protocol CameraCentralDelegate: AnyObject {
    func radioChanged(_ state: CameraRadioState)
    func discovered(_ peripheral: UUID, name: String)
    /// Connected, characteristics found and notifications on.
    func ready(_ peripheral: UUID, name: String)
    func disconnected(_ peripheral: UUID, reason: String)
    func received(_ peripheral: UUID, char: String, data: Data)
}

/// A Bluetooth central that only moves bytes. CoreBluetoothCentral is the real
/// one; the tests use a fake. Characteristic IDs are lowercase UUID strings
/// from Go's CameraLinkSpec.
public protocol CameraCentral: AnyObject {
    var delegate: CameraCentralDelegate? { get set }
    /// Starts the radio; the first time, macOS asks for Bluetooth permission.
    func activate()
    func scan(service: String)
    func stopScan()
    func connect(_ peripheral: UUID, spec: CameraLinkSpec)
    func disconnect(_ peripheral: UUID)
    func write(_ peripheral: UUID, char: String, data: Data) throws
    func read(_ peripheral: UUID, char: String) throws -> Data
}

/// Ties a CameraCentral to Go: connects devices whose name has the spec's
/// prefix, hands each connection to Go as a link handle, and passes bytes
/// both ways. It holds no camera knowledge of its own.
final class CameraLink: CameraCentralDelegate, @unchecked Sendable {
    let central: CameraCentral
    let spec: CameraLinkSpec
    weak var bridge: CameraBridge?

    private let lock = NSLock()
    private var enabled: Bool
    private var radioOn = false
    private var radioState = CameraRadioState.unknown
    private var nextHandle: Int64 = 1
    private var handles: [Int64: UUID] = [:]
    private var connected: [UUID: (handle: Int64, name: String)] = [:]
    private var connecting: Set<UUID> = []

    init(central: CameraCentral, spec: CameraLinkSpec, enabled: Bool) {
        self.central = central
        self.spec = spec
        self.enabled = enabled
    }

    // MARK: Switch

    /// Bluetooth control on or off. Off stops scanning and disconnects every
    /// camera at once.
    func setEnabled(_ on: Bool) {
        let (scan, drop, state): (Bool, [UUID], CameraRadioState) = lock.withLock {
            enabled = on
            let drop = on ? [] : Array(connected.keys) + Array(connecting)
            if !on { connecting.removeAll() }
            return (on && radioOn, drop, radioState)
        }
        if on { central.activate() }
        bridge?.radioChanged(state, enabled: on)
        if scan {
            central.scan(service: spec.service)
        } else {
            central.stopScan()
        }
        for p in drop { central.disconnect(p) }
    }

    // MARK: CameraCentralDelegate

    func radioChanged(_ state: CameraRadioState) {
        let (scan, on): (Bool, Bool) = lock.withLock {
            radioState = state
            radioOn = state == .poweredOn
            return (radioOn && enabled, enabled)
        }
        bridge?.radioChanged(state, enabled: on)
        if scan { central.scan(service: spec.service) }
    }

    func discovered(_ peripheral: UUID, name: String) {
        let go: Bool = lock.withLock {
            guard enabled, name.hasPrefix(spec.namePrefix),
                  connected[peripheral] == nil, !connecting.contains(peripheral) else { return false }
            connecting.insert(peripheral)
            return true
        }
        guard go else { return }
        central.connect(peripheral, spec: spec)
        DispatchQueue.global().asyncAfter(deadline: .now() + CameraBridge.connectTimeout) { [weak self] in
            guard let self, self.lock.withLock({ self.connecting.remove(peripheral) != nil }) else { return }
            self.central.disconnect(peripheral)
        }
    }

    func ready(_ peripheral: UUID, name: String) {
        let handle: Int64? = lock.withLock {
            guard enabled, connecting.remove(peripheral) != nil else { return nil }
            let h = nextHandle
            nextHandle += 1
            handles[h] = peripheral
            connected[peripheral] = (h, name)
            return h
        }
        guard let handle else {
            central.disconnect(peripheral)
            return
        }
        bridge?.attach(name: name, link: handle)
    }

    func disconnected(_ peripheral: UUID, reason: String) {
        let (gone, scan): ((handle: Int64, name: String)?, Bool) = lock.withLock {
            connecting.remove(peripheral)
            let gone = connected.removeValue(forKey: peripheral)
            if let gone { handles[gone.handle] = nil }
            return (gone, enabled && radioOn)
        }
        if let gone { bridge?.detached(id: gone.name, reason: reason) }
        // Scan again, so the camera is found when it comes back.
        if scan { central.scan(service: spec.service) }
    }

    func received(_ peripheral: UUID, char: String, data: Data) {
        guard let name = lock.withLock({ connected[peripheral]?.name }) else { return }
        bridge?.deliver(id: name, char: char, data: data)
    }

    // MARK: Go's side (the CameraHost callbacks)

    func write(handle: Int64, char: String, data: Data) throws {
        guard let p = lock.withLock({ handles[handle] }) else {
            throw SourceError(code: "", message: "camera link closed")
        }
        try central.write(p, char: char, data: data)
    }

    func read(handle: Int64, char: String) throws -> Data {
        guard let p = lock.withLock({ handles[handle] }) else {
            throw SourceError(code: "", message: "camera link closed")
        }
        return try central.read(p, char: char)
    }

    func close(handle: Int64) {
        guard let p = lock.withLock({ handles[handle] }) else { return }
        central.disconnect(p)
    }
}

// MARK: - CoreBluetooth

/// The real Bluetooth central. Everything CoreBluetooth touches runs on one
/// serial queue; write and read are called from Go's threads.
public final class CoreBluetoothCentral: NSObject, CameraCentral, CBCentralManagerDelegate, CBPeripheralDelegate,
    @unchecked Sendable {
    public weak var delegate: CameraCentralDelegate?

    private let queue = DispatchQueue(label: "com.imagethat.camera.bluetooth")
    private var manager: CBCentralManager?
    private var scanService: String?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var names: [UUID: String] = [:]
    private var specs: [UUID: CameraLinkSpec] = [:]
    private var chars: [UUID: [String: CBCharacteristic]] = [:]
    private var reads: [String: (DispatchSemaphore, Data?)] = [:]

    private static let readTimeout: TimeInterval = 2

    override public init() {
        super.init()
    }

    /// Creates the CBCentralManager, which asks for Bluetooth permission the
    /// first time. Called only while Bluetooth control is on.
    public func activate() {
        queue.async { [self] in
            if manager == nil { manager = CBCentralManager(delegate: self, queue: queue) }
        }
    }

    public func scan(service: String) {
        queue.async { [self] in
            scanService = service
            if manager?.state == .poweredOn {
                manager?.stopScan()
                manager?.scanForPeripherals(withServices: [CBUUID(string: service)])
            }
        }
    }

    public func stopScan() {
        queue.async { [self] in
            scanService = nil
            manager?.stopScan()
        }
    }

    public func connect(_ peripheral: UUID, spec: CameraLinkSpec) {
        queue.async { [self] in
            guard let p = peripherals[peripheral] else { return }
            specs[peripheral] = spec
            p.delegate = self
            manager?.connect(p)
        }
    }

    public func disconnect(_ peripheral: UUID) {
        queue.async { [self] in
            guard let p = peripherals[peripheral] else { return }
            manager?.cancelPeripheralConnection(p)
        }
    }

    public func write(_ peripheral: UUID, char: String, data: Data) throws {
        let ok: Bool = queue.sync {
            guard let p = peripherals[peripheral], p.state == .connected,
                  let ch = chars[peripheral]?[char] else { return false }
            p.writeValue(data, for: ch, type: .withResponse)
            return true
        }
        if !ok { throw SourceError(code: "", message: "camera not connected") }
    }

    public func read(_ peripheral: UUID, char: String) throws -> Data {
        let key = "\(peripheral)/\(char)"
        let wait = DispatchSemaphore(value: 0)
        let started: Bool = queue.sync {
            guard let p = peripherals[peripheral], p.state == .connected,
                  let ch = chars[peripheral]?[char] else { return false }
            reads[key] = (wait, nil)
            p.readValue(for: ch)
            return true
        }
        guard started else { throw SourceError(code: "", message: "\(char) is not readable here") }
        let timedOut = wait.wait(timeout: .now() + Self.readTimeout) == .timedOut
        let value: Data? = queue.sync { reads.removeValue(forKey: key)?.1 }
        guard !timedOut, let value else { throw SourceError(code: "", message: "no answer reading \(char)") }
        return value
    }

    // MARK: CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state: CameraRadioState
        switch central.state {
        case .poweredOn: state = .poweredOn
        case .poweredOff: state = .poweredOff
        case .unauthorized: state = .unauthorized
        case .unsupported: state = .unsupported
        default: state = .unknown
        }
        if state == .poweredOn, let service = scanService {
            central.scanForPeripherals(withServices: [CBUUID(string: service)])
        }
        delegate?.radioChanged(state)
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        peripherals[peripheral.identifier] = peripheral
        names[peripheral.identifier] = name
        delegate?.discovered(peripheral.identifier, name: name)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let spec = specs[peripheral.identifier] else { return }
        peripheral.discoverServices([CBUUID(string: spec.service), CBUUID(string: spec.batteryService)])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        delegate?.disconnected(peripheral.identifier, reason: error?.localizedDescription ?? "could not connect")
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                               error: Error?) {
        chars[peripheral.identifier] = nil
        delegate?.disconnected(peripheral.identifier, reason: error?.localizedDescription ?? "disconnected")
    }

    // MARK: CBPeripheralDelegate

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for service in peripheral.services ?? [] {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let spec = specs[peripheral.identifier] else { return }
        for ch in service.characteristics ?? [] {
            let id = ch.uuid.uuidString.lowercased()
            chars[peripheral.identifier, default: [:]][id] = ch
            if id == spec.notify { peripheral.setNotifyValue(true, for: ch) }
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                           error: Error?) {
        guard let spec = specs[peripheral.identifier],
              characteristic.uuid.uuidString.lowercased() == spec.notify else { return }
        if characteristic.isNotifying, error == nil {
            delegate?.ready(peripheral.identifier, name: names[peripheral.identifier] ?? "")
        } else {
            manager?.cancelPeripheralConnection(peripheral)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let id = characteristic.uuid.uuidString.lowercased()
        let key = "\(peripheral.identifier)/\(id)"
        if let pending = reads[key] {
            reads[key] = (pending.0, characteristic.value)
            pending.0.signal()
            return
        }
        guard let value = characteristic.value, !value.isEmpty else { return }
        delegate?.received(peripheral.identifier, char: id, data: value)
    }
}
