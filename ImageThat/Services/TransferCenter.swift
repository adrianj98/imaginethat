import Foundation

/// How one file of a copy batch is getting on.
public enum TransferState: Equatable, Sendable {
    case queued, copying, done, cancelled
    /// The same file was already at the destination.
    case skipped
    case failed(String)
}

/// A different file already has the name a copy wanted.
public struct TransferConflict: LocalizedError {
    public let name: String
    public var errorDescription: String? { "A different file named \(name) is already there" }
}

/// Thrown by a job whose file is already at the destination.
public struct TransferSkip: Error {
    public let size: Int64

    public init(size: Int64) {
        self.size = size
    }
}

public struct TransferFile: Identifiable, Sendable {
    public let id = UUID()
    public let name: String
    public var done: Int64 = 0
    public var total: Int64 = 0
    /// Reads the engine has had to retry so far.
    public var retries: Int64 = 0
    /// The engine is checking the copy against its source.
    public var verifying = false
    public var state: TransferState = .queued
    public var startTime: Date?

    public init(name: String) {
        self.name = name
    }

    public var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }
}

/// Files copied together: one import, or one item dragged to another vault.
public struct TransferBatch: Identifiable, Sendable {
    public let id = UUID()
    public let destination: String
    public let startTime = Date()
    public var files: [TransferFile]
    public var isRunning = true

    public init(destination: String, files: [TransferFile]) {
        self.destination = destination
        self.files = files
    }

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
        if isRunning, let file = currentFile {
            if file.verifying {
                parts.append("verifying")
            } else if file.retries > 0 {
                parts.append("retrying")
            }
        }
        return parts.joined(separator: " · ")
    }
}

/// Hands one file's progress to the TransferCenter, at most five times a
/// second however fast the bytes arrive.
public final class TransferReporter: @unchecked Sendable {
    private let send: @Sendable (Int64, Int64, Int64, Bool) -> Void
    private let lock = NSLock()
    private var lastSent = Date.distantPast
    private var lastTotal: Int64 = 0

    public init(send: @escaping @Sendable (Int64, Int64, Int64, Bool) -> Void) {
        self.send = send
    }

    /// The file's size as last reported.
    public var total: Int64 { lock.withLock { lastTotal } }

    public func report(done: Int64, total: Int64, retries: Int64 = 0, verifying: Bool = false) {
        lock.lock()
        let now = Date()
        // A finished file always gets through: a fast copy may end inside the
        // 0.2 s window, and dropping that report would leave its size unknown.
        let finished = total > 0 && done >= total
        let due = finished || now.timeIntervalSince(lastSent) >= 0.2
        if due { lastSent = now }
        lastTotal = total
        lock.unlock()
        if due { send(done, total, retries, verifying) }
    }
}

/// Runs every copy batch and remembers how each one went, for the Copies
/// window. Batches run side by side; the files of one batch run in order, and
/// a file that fails does not stop the rest. File names are decrypted, so this
/// stays in memory and is gone when the app quits.
@MainActor
public final class TransferCenter: ObservableObject {
    public struct Job: Sendable {
        public let name: String
        public let run: @Sendable (TransferReporter) async throws -> Void

        public init(name: String, run: @escaping @Sendable (TransferReporter) async throws -> Void) {
            self.name = name
            self.run = run
        }
    }

    /// Newest first.
    @Published public private(set) var batches: [TransferBatch] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]
    /// What each listed batch was asked to do, for Retry Failed.
    private var work: [UUID: (jobs: [Job], onFinish: @MainActor (TransferBatch) -> Void)] = [:]

    public init() {}

    public var hasRunningCopies: Bool { !tasks.isEmpty }

    @discardableResult
    public func start(destination: String, jobs: [Job],
                      onFinish: @escaping @MainActor (TransferBatch) -> Void = { _ in }) -> UUID {
        let batch = TransferBatch(destination: destination, files: jobs.map { TransferFile(name: $0.name) })
        let id = batch.id
        batches.insert(batch, at: 0)
        work[id] = (jobs, onFinish)
        launch(id, Array(jobs.indices))
        return id
    }

    /// Runs the failed files of a finished batch again, in place.
    public func retryFailed(_ id: UUID) {
        guard tasks[id] == nil, let batch = batches.first(where: { $0.id == id }) else { return }
        let failed = batch.files.indices.filter { batch.files[$0].isFailed }
        guard !failed.isEmpty else { return }
        update(id) { batch in
            batch.isRunning = true
            for index in failed {
                batch.files[index].state = .queued
                batch.files[index].done = 0
                batch.files[index].retries = 0
                batch.files[index].startTime = nil
            }
        }
        launch(id, failed)
    }

    private func launch(_ id: UUID, _ indices: [Int]) {
        guard let (jobs, onFinish) = work[id] else { return }
        tasks[id] = Task {
            await run(id, jobs, indices)
            tasks[id] = nil
            update(id) { batch in
                batch.isRunning = false
                for index in batch.files.indices where [.queued, .copying].contains(batch.files[index].state) {
                    batch.files[index].state = .cancelled
                }
            }
            if let finished = batches.first(where: { $0.id == id }) { onFinish(finished) }
        }
    }

    private func run(_ id: UUID, _ jobs: [Job], _ indices: [Int]) async {
        for index in indices {
            let job = jobs[index]
            guard !Task.isCancelled else { return }
            update(id) {
                $0.files[index].state = .copying
                $0.files[index].startTime = Date()
            }
            let reporter = TransferReporter { [weak self] done, total, retries, verifying in
                Task { @MainActor in self?.progress(id, index, done, total, retries, verifying) }
            }
            do {
                try await job.run(reporter)
                update(id) {
                    $0.files[index].state = .done
                    $0.files[index].done = $0.files[index].total
                    $0.files[index].verifying = false
                }
            } catch let skip as TransferSkip {
                update(id) {
                    $0.files[index].state = .skipped
                    $0.files[index].total = skip.size
                    $0.files[index].done = skip.size
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                update(id) { $0.files[index].state = .failed(error.localizedDescription) }
            }
        }
    }

    /// Progress arrives on its own tasks, so some can land after the file ended.
    private func progress(_ id: UUID, _ index: Int, _ done: Int64, _ total: Int64, _ retries: Int64,
                          _ verifying: Bool) {
        update(id) {
            guard $0.files[index].state == .copying else { return }
            $0.files[index].done = done
            $0.files[index].total = total
            $0.files[index].retries = retries
            $0.files[index].verifying = verifying
        }
    }

    private func update(_ id: UUID, _ change: (inout TransferBatch) -> Void) {
        guard let index = batches.firstIndex(where: { $0.id == id }) else { return }
        change(&batches[index])
    }

    public func cancel(_ id: UUID) {
        tasks[id]?.cancel()
    }

    public func cancelAll() {
        tasks.values.forEach { $0.cancel() }
    }

    public func clearFinished() {
        batches.removeAll { !$0.isRunning }
        work = work.filter { tasks[$0.key] != nil }
    }
}
