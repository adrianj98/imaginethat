import Combine
import Foundation

/// How one file of a copy batch is getting on.
public enum TransferState: Equatable, Sendable {
    case queued, copying, done, cancelled
    /// The same file was already at the destination.
    case skipped
    case failed(String)

    init(_ status: BatchItemStatus) {
        switch status.state {
        case .queued: self = .queued
        case .running: self = .copying
        case .done: self = .done
        case .skipped: self = .skipped
        case .cancelled: self = .cancelled
        case .failed: self = .failed(status.error)
        }
    }
}

public struct TransferFile: Identifiable, Sendable {
    /// Its place in the batch.
    public let id: Int
    public let name: String
    public var done: Int64 = 0
    public var total: Int64 = 0
    /// Reads Go has had to retry so far.
    public var retries: Int64 = 0
    public var state: TransferState = .queued
    public var startTime: Date?

    public var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }
}

/// Files copied together: one import, or one item dragged to another source.
public struct TransferBatch: Identifiable, Sendable {
    public let id: String
    public let destination: String
    public var files: [TransferFile]
    public var isRunning: Bool

    public var copiedCount: Int { files.filter { $0.state == .done }.count }
    public var failedCount: Int { files.filter(\.isFailed).count }
    public var cancelledCount: Int { files.filter { $0.state == .cancelled }.count }
    public var skippedCount: Int { files.filter { $0.state == .skipped }.count }
    public var currentFile: TransferFile? { files.first { $0.state == .copying } }
    public var currentPosition: Int { (files.firstIndex { $0.state == .copying } ?? 0) + 1 }

    /// Finished files plus the part of the current one that has arrived.
    public var fraction: Double {
        guard !files.isEmpty else { return 0 }
        let finished = files.filter { $0.state != .queued && $0.state != .copying }.count
        var part = 0.0
        if let file = currentFile, file.total > 0 { part = Double(file.done) / Double(file.total) }
        return (Double(finished) + part) / Double(files.count)
    }

    public var title: String {
        let what = files.count == 1 ? files[0].name : "\(files.count) files"
        return "\(what) to \(destination)"
    }

    public var summary: String {
        var parts = ["\(copiedCount) of \(files.count) copied"]
        if skippedCount > 0 { parts.append("\(skippedCount) already there") }
        if failedCount > 0 { parts.append("\(failedCount) failed") }
        if !isRunning, cancelledCount > 0 { parts.append("\(cancelledCount) cancelled") }
        if isRunning, let file = currentFile, file.retries > 0 { parts.append("retrying") }
        return parts.joined(separator: " · ")
    }
}

/// The copy-batch calls of the bridge, so the Copies window can be tested
/// without Go.
public protocol CopyBatchBridge: AnyObject, Sendable {
    /// Every batch, oldest first, delivered on the main thread.
    var batchUpdates: AnyPublisher<[BatchStatus], Never> { get }
    func copyStart(items: [CopyItem]) async throws -> String
    func batchCancel(id: String) async
    func cancelAll() async
    func retryFailed(id: String) async throws
    func clearFinished() async
}

extension SourceBridge: CopyBatchBridge {
    public var batchUpdates: AnyPublisher<[BatchStatus], Never> { $batches.eraseToAnyPublisher() }
}

/// The Copies window's model. Go runs the batches; this draws what Go reports
/// and passes the buttons through. File names can be decrypted, so it all
/// stays in memory.
@MainActor
public final class TransferCenter: ObservableObject {
    /// Newest first.
    @Published public private(set) var batches: [TransferBatch] = []
    /// Why the last call Go refused failed, for the app's error alert.
    @Published public private(set) var lastError: String?

    private let bridge: CopyBatchBridge
    private var latest: [BatchStatus] = []
    private var subscription: AnyCancellable?
    /// Display names of the destinations, by batch ID.
    private var destinations: [String: String] = [:]
    private var onFinish: [String: @MainActor (TransferBatch) -> Void] = [:]
    /// Batches whose current run has reported its finish.
    private var reported: Set<String> = []
    /// When each running file was first seen running, by "batch/index".
    private var startTimes: [String: Date] = [:]

    public init(bridge: CopyBatchBridge = SourceBridge.shared) {
        self.bridge = bridge
        subscription = bridge.batchUpdates
            .receive(on: DispatchQueue.main)
            .sink { [weak self] statuses in
                MainActor.assumeIsolated { self?.apply(statuses) }
            }
    }

    public var hasRunningCopies: Bool { batches.contains(where: \.isRunning) }

    /// Starts a batch in Go and returns its ID. `onFinish` runs each time the
    /// batch finishes, a Retry Failed included.
    @discardableResult
    public func start(items: [CopyItem], destination: String,
                      onFinish: @escaping @MainActor (TransferBatch) -> Void = { _ in }) async throws -> String {
        let id = try await bridge.copyStart(items: items)
        destinations[id] = destination
        self.onFinish[id] = onFinish
        apply(latest)
        return id
    }

    public func cancel(_ id: String) {
        Task { await bridge.batchCancel(id: id) }
    }

    public func cancelAll() async {
        await bridge.cancelAll()
    }

    /// Runs the failed files of a finished batch again, in place.
    public func retryFailed(_ id: String) {
        Task {
            do {
                try await bridge.retryFailed(id: id)
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    public func clearFinished() {
        for batch in batches where !batch.isRunning {
            destinations[batch.id] = nil
            onFinish[batch.id] = nil
            reported.remove(batch.id)
            startTimes = startTimes.filter { !$0.key.hasPrefix(batch.id + "/") }
        }
        Task { await bridge.clearFinished() }
    }

    private func apply(_ statuses: [BatchStatus]) {
        latest = statuses
        batches = statuses.reversed().map(batch)
        for batch in batches {
            guard !batch.isRunning else {
                reported.remove(batch.id)
                continue
            }
            guard let finish = onFinish[batch.id], !reported.contains(batch.id) else { continue }
            reported.insert(batch.id)
            finish(batch)
        }
    }

    private func batch(_ status: BatchStatus) -> TransferBatch {
        let files = status.items.enumerated().map { index, item in
            let key = "\(status.id)/\(index)"
            switch item.state {
            case .running: if startTimes[key] == nil { startTimes[key] = Date() }
            case .queued: startTimes[key] = nil
            default: break
            }
            return TransferFile(id: index, name: (item.toPath as NSString).lastPathComponent, done: item.done,
                                total: item.total, retries: item.retries, state: TransferState(item),
                                startTime: startTimes[key])
        }
        let fallback = status.items.first.map { ($0.toPath as NSString).deletingLastPathComponent } ?? ""
        return TransferBatch(id: status.id, destination: destinations[status.id] ?? fallback,
                             files: files, isRunning: !status.finished)
    }
}
