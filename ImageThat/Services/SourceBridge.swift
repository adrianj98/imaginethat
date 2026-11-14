import Foundation
import CLibGocryptfs

// MARK: - Errors

/// A failure from the Source exports. `code` is one of core/errcode's codes
/// ("not_found", "wrong_password" ...), or empty when the error has none.
public struct SourceError: LocalizedError, Equatable, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    /// Splits Go's "<code>: <message>". Only core/errcode's codes count as
    /// codes: plenty of uncoded errors also start "source: ...".
    public init(parsing text: String) {
        if let colon = text.range(of: ": "), Self.knownCodes.contains(String(text[..<colon.lowerBound])) {
            self.init(code: String(text[..<colon.lowerBound]), message: String(text[colon.upperBound...]))
        } else {
            self.init(code: "", message: text)
        }
    }

    public var errorDescription: String? { message }

    private static let knownCodes: Set<String> = [
        "wrong_access_password", "wrong_password", "cert_mismatch", "no_config", "not_found", "exists",
        "invalid_path", "closed", "locked", "read_only", "forbidden", "cancelled", "not_connected", "auth",
        "unsupported", "bluetooth_off", "no_route", "wifi_not_joined", "timeout", "unreachable", "rejected",
        "not_allowed", "busy",
    ]
}

// MARK: - Models (the JSON of the Source exports)

public enum SourceFieldKind: String, Decodable, Sendable {
    case text, password, folder, signin
}

public struct SourceField: Decodable, Hashable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let kind: SourceFieldKind
    public let required: Bool

    private enum CodingKeys: String, CodingKey {
        case id = "ID", label = "Label", kind = "Kind", required = "Required"
    }
}

public struct SourceTypeView: Decodable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let icon: String
    public let section: String
    public let order: Int
    public let singleInstance: Bool
    public let fields: [SourceField]
    public let canAdd: Bool

    private enum CodingKeys: String, CodingKey {
        case id = "ID", name = "Name", icon = "Icon", section = "Section", order = "Order"
        case singleInstance = "SingleInstance", fields = "Fields", canAdd = "CanAdd"
    }
}

public enum SourceStatus: String, Decodable, Sendable {
    case ready, offline, locked, connecting
}

public struct SourceRow: Decodable, Hashable, Sendable, Identifiable {
    public let sourceID: String
    public let name: String
    public let path: String
    public let icon: String
    /// Empty for a saved source whose type this build does not have.
    public let section: String
    public let status: SourceStatus
    public let removable: Bool

    public var id: String { sourceID }

    private enum CodingKeys: String, CodingKey {
        case sourceID = "SourceID", name = "Name", path = "Path", icon = "Icon", section = "Section"
        case status = "Status", removable = "Removable"
    }
}

public enum SourceEntryKind: String, Decodable, Sendable {
    case image, video, dir, other
}

public struct SourceEntry: Decodable, Hashable, Sendable {
    public let name: String
    public let size: Int64
    public let modTime: Date
    public let kind: SourceEntryKind
    public let contentType: String
    public let vaultRoot: Bool

    private enum CodingKeys: String, CodingKey {
        case name = "Name", size = "Size", modTime = "ModTime", kind = "Kind"
        case contentType = "ContentType", vaultRoot = "VaultRoot"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        size = try c.decode(Int64.self, forKey: .size)
        kind = try c.decode(SourceEntryKind.self, forKey: .kind)
        contentType = try c.decode(String.self, forKey: .contentType)
        vaultRoot = try c.decode(Bool.self, forKey: .vaultRoot)
        let time = try c.decode(String.self, forKey: .modTime)
        guard let date = Self.parseGoTime(time) else {
            throw DecodingError.dataCorruptedError(forKey: .modTime, in: c, debugDescription: "bad time \(time)")
        }
        modTime = date
    }

    private static let timeFormatter = ISO8601DateFormatter()

    /// Go writes RFC 3339 with anything from no fraction to nine digits, which
    /// is more than `ISO8601DateFormatter` accepts, so the fraction is split off.
    private static func parseGoTime(_ text: String) -> Date? {
        var whole = text
        var fraction = 0.0
        if let dot = text.firstIndex(of: "."),
           let end = text[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            fraction = Double("0" + text[dot..<end]) ?? 0
            whole.removeSubrange(dot..<end)
        }
        return timeFormatter.date(from: whole)?.addingTimeInterval(fraction)
    }
}

public struct CopyItem: Codable, Hashable, Sendable {
    public let fromSource: String
    public let fromPath: String
    public let toSource: String
    public let toPath: String

    public init(fromSource: String, fromPath: String, toSource: String, toPath: String) {
        self.fromSource = fromSource
        self.fromPath = fromPath
        self.toSource = toSource
        self.toPath = toPath
    }

    /// A file on this Mac, read by Go's reserved `local` source, which takes
    /// the absolute path without its leading slash.
    public init(localFile: URL, toSource: String, toPath: String) {
        self.init(fromSource: "local", fromPath: String(localFile.standardizedFileURL.path.dropFirst()),
                  toSource: toSource, toPath: toPath)
    }

    private enum CodingKeys: String, CodingKey {
        case fromSource = "FromSource", fromPath = "FromPath", toSource = "ToSource", toPath = "ToPath"
    }
}

public enum CopyItemState: String, Decodable, Sendable {
    case queued, running, done, skipped, failed, cancelled
}

public struct BatchItemStatus: Decodable, Hashable, Sendable {
    public let fromSource: String
    public let fromPath: String
    public let toSource: String
    public let toPath: String
    public let state: CopyItemState
    public let done: Int64
    public let total: Int64
    public let retries: Int64
    public let errorCode: String
    public let error: String

    private enum CodingKeys: String, CodingKey {
        case fromSource = "FromSource", fromPath = "FromPath", toSource = "ToSource", toPath = "ToPath"
        case state = "State", done = "Done", total = "Total", retries = "Retries"
        case errorCode = "ErrorCode", error = "Error"
    }
}

public struct BatchStatus: Decodable, Hashable, Sendable, Identifiable {
    public let id: String
    public let items: [BatchItemStatus]
    public let finished: Bool

    private enum CodingKeys: String, CodingKey {
        case id = "ID", items = "Items", finished = "Finished"
    }
}

public struct SourceAction: Decodable, Hashable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let icon: String
    public let enabled: Bool

    private enum CodingKeys: String, CodingKey {
        case id = "ID", label = "Label", icon = "Icon", enabled = "Enabled"
    }
}

/// Where the app last was: `SourceLast`. Both empty when nothing is saved.
public struct SourceLocation: Decodable, Hashable, Sendable {
    public let id: String
    public let path: String
}

public struct CacheJobProgress: Hashable, Sendable {
    public let done: Int64
    public let total: Int64
    public let retries: Int64
}

private struct SourceEvent: Decodable {
    let kind: String
    let job: String
    let message: String

    private enum CodingKeys: String, CodingKey {
        case kind = "Kind", job = "Job", message = "Message"
    }
}

private struct SourceResult<Value: Decodable>: Decodable {
    let ok: Value?
    let error: String?
}

// MARK: - Bridge

/// The Source exports of libgocryptfs (see CLibGocryptfs/libgocryptfs.h), typed.
///
/// An export can block on Touch ID or the network, so every method runs its
/// export on a queue of its own, never the main thread. `types`, `rows` and
/// `batches` change only on the main thread: read them there.
public final class SourceBridge: ObservableObject, @unchecked Sendable {
    public static let shared = SourceBridge()

    @Published public private(set) var types: [SourceTypeView] = []
    @Published public private(set) var rows: [SourceRow] = []
    @Published public private(set) var batches: [BatchStatus] = []

    private let calls = DispatchQueue(label: "com.imagethat.sourcebridge", qos: .userInitiated, attributes: .concurrent)
    /// Serial, so state published from successive events lands in order.
    private let publishing = DispatchQueue(label: "com.imagethat.sourcebridge.publish", qos: .userInitiated)

    private enum CacheJobEnd {
        case awaited(CheckedContinuation<String, Never>)
        case arrived(message: String)
    }
    public static let thumbnailCallLimit = 8
    private let thumbnailCalls = CallLimiter(limit: SourceBridge.thumbnailCallLimit)

    private let cacheJobsLock = NSLock()
    private var cacheJobEnds: [String: CacheJobEnd] = [:]

    private init() {}

    // MARK: Events

    /// The host's `emit` callback: takes a JSON event on any thread and returns
    /// at once.
    public func emit(_ eventJSON: String) {
        guard let event = try? JSONDecoder().decode(SourceEvent.self, from: Data(eventJSON.utf8)) else { return }
        switch event.kind {
        case "sidebar":
            publish(SourceRows, into: \.rows) { _ in }
            publish(SourceTypes, into: \.types) { _ in }
        case "copies":
            publish(SourceBatches, into: \.batches) { _ in }
        case "cache":
            cacheJobEnded(event.job, message: event.message)
        default:
            break
        }
    }

    private func publish<Value: Decodable & Sendable>(
        _ read: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?,
        into keyPath: ReferenceWritableKeyPath<SourceBridge, Value>,
        then finish: @escaping @Sendable (Result<Value, Error>) -> Void
    ) {
        publishing.async { [self] in
            do {
                let value: Value = try Self.decode(read())
                DispatchQueue.main.async { [self] in
                    self[keyPath: keyPath] = value
                    finish(.success(value))
                }
            } catch {
                finish(.failure(error))
            }
        }
    }

    private func load<Value: Decodable & Sendable>(
        _ read: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?,
        into keyPath: ReferenceWritableKeyPath<SourceBridge, Value>
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            publish(read, into: keyPath) { continuation.resume(with: $0) }
        }
    }

    // MARK: Set-up

    public func managerInit(directory: String, host: SourceHost) async throws {
        nonisolated(unsafe) let host = host
        let rc = await run { SourceManagerInit(directory, host) }
        switch rc {
        case 0: return
        case -4: throw SourceError(code: "exists", message: "The source manager is already running")
        case -5: throw SourceError(code: "", message: "The saved sources could not be read")
        default: throw SourceError(code: "", message: "The source manager could not start (\(rc))")
        }
    }

    public func configureCache(directory: String, budgetBytes: Int64) async throws {
        try await runChecking { SourceConfigureCache(directory, budgetBytes) }
    }

    public func restore() async {
        await run { SourceRestore() }
    }

    // MARK: Sources

    /// `SourceTypes`, also published as `types`.
    @discardableResult
    public func loadTypes() async throws -> [SourceTypeView] {
        try await load(SourceTypes, into: \.types)
    }

    /// `SourceRows`, also published as `rows`.
    @discardableResult
    public func loadRows() async throws -> [SourceRow] {
        try await load(SourceRows, into: \.rows)
    }

    /// Returns the new source's ID.
    public func add(typeID: String, values: [String: String]) async throws -> String {
        let json = try Self.encode(values)
        return try await runDecoding { SourceAdd(typeID, json) }
    }

    public func remove(sourceID: String) async throws {
        try await runChecking { SourceRemove(sourceID) }
    }

    public func list(sourceID: String, path: String) async throws -> [SourceEntry] {
        try await runDecoding { SourceList(sourceID, path) }
    }

    // MARK: Reading

    /// Returns a file handle for `readAt`, `fileSize` and `closeFile`.
    public func open(sourceID: String, path: String) async throws -> Int64 {
        try await runThrowing { try Self.openBlocking(sourceID: sourceID, path: path) }
    }

    /// Up to `length` bytes into memory; shorter only at the end of the file.
    public func readAt(file: Int64, offset: Int64, length: Int) async throws -> Data {
        try await runThrowing { try Self.readAtBlocking(file: file, offset: offset, length: length) }
    }

    public func fileSize(file: Int64) async throws -> Int64 {
        try await runThrowing { try Self.fileSizeBlocking(file: file) }
    }

    public func closeFile(_ file: Int64) async {
        await run { SourceCloseFile(file) }
    }

    // MARK: Reading on the calling thread

    // For the video loader and decoder, which make synchronous reads from
    // threads of their own. These can wait on Touch ID or the network, so they
    // must never run on the main thread.

    static func openBlocking(sourceID: String, path: String) throws -> Int64 {
        var failure: UnsafeMutablePointer<CChar>?
        let handle = SourceOpen(sourceID, path, &failure)
        guard handle >= 0 else { throw takeError(failure) }
        return handle
    }

    static func readAtBlocking(file: Int64, offset: Int64, length: Int) throws -> Data {
        var buffer = Data(count: length)
        var failure: UnsafeMutablePointer<CChar>?
        let count = buffer.withUnsafeMutableBytes {
            SourceReadAt(file, offset, $0.baseAddress, Int64($0.count), &failure)
        }
        guard count >= 0 else { throw takeError(failure) }
        buffer.count = Int(count)
        return buffer
    }

    static func fileSizeBlocking(file: Int64) throws -> Int64 {
        let size = SourceFileSize(file)
        guard size >= 0 else { throw SourceError(code: "", message: "source: no open file \(file)") }
        return size
    }

    /// A JPEG preview, or nil when the file has none. Each call holds a thread
    /// for as long as the network or decoder takes, so a large grid queues
    /// here instead of blocking a thread per cell.
    public func thumbnail(sourceID: String, path: String, maxEdge: Int) async throws -> Data? {
        try await thumbnailCalls.run {
            try await runThrowing {
                let result = SourceThumbnail(sourceID, path, Int32(maxEdge))
                defer { GocryptfsFreeDecryptResult(result) }
                if let failure = result.error { throw SourceError(parsing: String(cString: failure)) }
                guard let bytes = result.data, result.size > 0 else { return nil }
                return Data(bytes: bytes, count: Int(result.size))
            }
        }
    }

    // MARK: Vaults

    /// Returns the vault's ID, usable as a source ID. An empty `password` uses
    /// the saved one; `save` keeps a password that opens the vault.
    public func unlock(sourceID: String, root: String, password: String, save: Bool) async throws -> String {
        try await runDecoding { SourceUnlock(sourceID, root, password, save ? 1 : 0) }
    }

    public func lock(sourceID: String) async throws {
        try await runChecking { SourceLock(sourceID) }
    }

    // MARK: Changing files

    public func mkdir(sourceID: String, path: String) async throws {
        try await runChecking { SourceMkdir(sourceID, path) }
    }

    public func delete(sourceID: String, path: String) async throws {
        try await runChecking { SourceDelete(sourceID, path) }
    }

    public func rename(sourceID: String, from: String, to: String) async throws {
        try await runChecking { SourceRename(sourceID, from, to) }
    }

    /// Returns a writer: nothing appears at `path` until `commit`, and `abort`
    /// discards it. Either one ends the writer.
    public func create(sourceID: String, path: String) async throws -> Int64 {
        try await runHandle { SourceCreate(sourceID, path, $0) }
    }

    public func write(writer: Int64, data: Data) async throws {
        guard !data.isEmpty else { return }
        try await runThrowing {
            var failure: UnsafeMutablePointer<CChar>?
            let count = data.withUnsafeBytes { SourceWrite(writer, $0.baseAddress, Int64($0.count), &failure) }
            guard count >= 0 else { throw Self.takeError(failure) }
            guard count == data.count else {
                throw SourceError(code: "", message: "source: short write of \(count) of \(data.count) bytes")
            }
        }
    }

    public func commit(writer: Int64) async throws {
        try await runChecking { SourceCommit(writer) }
    }

    public func abort(writer: Int64) async {
        await run { SourceAbort(writer) }
    }

    // MARK: Copy batches

    /// Returns the batch's ID; progress arrives through `batches`.
    public func copyStart(items: [CopyItem]) async throws -> String {
        let json = try Self.encode(items)
        return try await runDecoding { SourceCopyStart(json) }
    }

    /// `SourceBatches`, also published as `batches`.
    @discardableResult
    public func loadBatches() async throws -> [BatchStatus] {
        try await load(SourceBatches, into: \.batches)
    }

    public func batchCancel(id: String) async {
        await run { SourceBatchCancel(id) }
    }

    public func cancelAll() async {
        await run { SourceCancelAll() }
    }

    /// Forgets the finished batches; `batches` follows.
    public func clearFinished() async {
        await run { SourceClearFinished() }
    }

    public func retryFailed(id: String) async throws {
        try await runChecking { SourceRetryFailed(id) }
    }

    // MARK: Offline files

    /// Returns the job's ID; `waitForCache` follows it to its end.
    public func cacheStart(sourceID: String, path: String) async throws -> String {
        try await runDecoding { SourceCacheStart(sourceID, path) }
    }

    /// The job's progress, or nil once it has ended.
    public func cacheProgress(job: String) async -> CacheJobProgress? {
        await run {
            var done: Int64 = 0, total: Int64 = 0, retries: Int64 = 0
            guard SourceCacheProgress(job, &done, &total, &retries) == 0 else { return nil }
            return CacheJobProgress(done: done, total: total, retries: retries)
        }
    }

    public func cacheCancel(job: String) async {
        await run { SourceCacheCancel(job) }
    }

    /// Reports the job's progress until it ends. Cancelling the task cancels
    /// the job and throws `CancellationError`, as does Go cancelling it because
    /// its source went away.
    public func waitForCache(job: String, onProgress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        let poller = Task.detached { [self] () -> CacheJobProgress? in
            var last: CacheJobProgress?
            while !Task.isCancelled, let progress = await cacheProgress(job: job) {
                last = progress
                onProgress(progress.done, progress.total)
                try? await Task.sleep(for: .milliseconds(200))
            }
            return last
        }
        let message = await withTaskCancellationHandler {
            await cacheJobEnd(job)
        } onCancel: { [self] in
            Task.detached { await self.cacheCancel(job: job) }
        }
        poller.cancel()
        let last = await poller.value

        guard !message.isEmpty else {
            if let last, last.total > 0 { onProgress(last.total, last.total) }
            return
        }
        let error = SourceError(parsing: message)
        throw Task.isCancelled || error.code == "cancelled" ? CancellationError() : error
    }

    /// The `cache` event's message, which can arrive before anyone waits.
    private func cacheJobEnd(_ job: String) async -> String {
        await withCheckedContinuation { continuation in
            let arrived: String? = cacheJobsLock.withLock {
                if case .arrived(let message) = cacheJobEnds[job] {
                    cacheJobEnds[job] = nil
                    return message
                }
                cacheJobEnds[job] = .awaited(continuation)
                return nil
            }
            if let arrived { continuation.resume(returning: arrived) }
        }
    }

    private func cacheJobEnded(_ job: String, message: String) {
        let waiting: CheckedContinuation<String, Never>? = cacheJobsLock.withLock {
            if case .awaited(let continuation) = cacheJobEnds[job] {
                cacheJobEnds[job] = nil
                return continuation
            }
            cacheJobEnds[job] = .arrived(message: message)
            return nil
        }
        waiting?.resume(returning: message)
    }

    public func isCached(sourceID: String, path: String) async throws -> Bool {
        try await runDecoding { SourceIsCached(sourceID, path) }
    }

    public func canCache(sourceID: String) async throws -> Bool {
        try await runDecoding { SourceCanCache(sourceID) }
    }

    /// The parts held locally, as fractions of the file's length.
    public func cachedRanges(sourceID: String, path: String) async throws -> [ClosedRange<Double>] {
        let pairs: [[Double]] = try await runDecoding { SourceCachedRanges(sourceID, path) }
        return pairs.compactMap { pair in
            guard pair.count == 2, pair[0] <= pair[1] else { return nil }
            return max(0, pair[0])...min(1, pair[1])
        }
    }

    public func uncache(sourceID: String, path: String) async throws {
        try await runChecking { SourceUncache(sourceID, path) }
    }

    public func prefetch(sourceID: String, path: String, head: Int64, tail: Int64) async throws {
        try await runChecking { SourcePrefetch(sourceID, path, head, tail) }
    }

    // MARK: Actions and location

    public func actions(sourceID: String) async throws -> [SourceAction] {
        try await runDecoding { SourceActions(sourceID) }
    }

    public func runAction(sourceID: String, action: String, args: [String: String] = [:]) async throws {
        let json = try Self.encode(args)
        try await runChecking { SourceRunAction(sourceID, action, json) }
    }

    public func setLast(sourceID: String, path: String) async throws {
        try await runChecking { SourceSetLast(sourceID, path) }
    }

    public func last() async throws -> SourceLocation {
        try await runDecoding { SourceLast() }
    }

    // MARK: Calling the exports

    private func run<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            calls.async { continuation.resume(returning: work()) }
        }
    }

    private func runThrowing<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            calls.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    private func runDecoding<Value: Decodable & Sendable>(
        _ work: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?
    ) async throws -> Value {
        try await runThrowing { try Self.decode(work()) }
    }

    /// For the exports whose result is only success or an error.
    private func runChecking(_ work: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?) async throws {
        let _: Bool = try await runDecoding(work)
    }

    /// For the exports that return a handle and set `*err` on failure.
    private func runHandle(
        _ work: @escaping @Sendable (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int64
    ) async throws -> Int64 {
        try await runThrowing {
            var failure: UnsafeMutablePointer<CChar>?
            let handle = work(&failure)
            guard handle >= 0 else { throw Self.takeError(failure) }
            return handle
        }
    }

    /// Reads and frees a JSON result.
    private static func decode<Value: Decodable>(_ raw: UnsafeMutablePointer<CChar>?) throws -> Value {
        guard let raw else { throw SourceError(code: "", message: "source: no result") }
        defer { SourceFree(raw) }
        let result = try JSONDecoder().decode(SourceResult<Value>.self, from: Data(bytes: raw, count: strlen(raw)))
        if let error = result.error { throw SourceError(parsing: error) }
        guard let value = result.ok else { throw SourceError(code: "", message: "source: empty result") }
        return value
    }

    /// Reads and frees an error set through `*err`.
    private static func takeError(_ raw: UnsafeMutablePointer<CChar>?) -> SourceError {
        guard let raw else { return SourceError(code: "", message: "source: unknown error") }
        defer { SourceFree(raw) }
        return SourceError(parsing: String(cString: raw))
    }

    private static func encode(_ value: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }
}

/// Runs at most `limit` calls at once; the rest wait their turn, in order, and
/// a cancelled waiter leaves at once.
public final class CallLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private var free: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    public init(limit: Int) {
        free = limit
    }

    public func run<Value>(_ work: () async throws -> Value) async throws -> Value {
        try await acquire()
        defer { release() }
        return try await work()
    }

    private func acquire() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if free > 0 {
                        free -= 1
                        continuation.resume()
                    } else {
                        waiters.append((id, continuation))
                    }
                }
            }
        } onCancel: {
            let waiter = lock.withLock {
                waiters.firstIndex { $0.id == id }.map { waiters.remove(at: $0) }
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    private func release() {
        let next: CheckedContinuation<Void, Error>? = lock.withLock {
            if waiters.isEmpty {
                free += 1
                return nil
            }
            return waiters.removeFirst().continuation
        }
        next?.resume()
    }
}
