import Foundation

/// Runs blocking engine reads for things not on screen, such as thumbnails.
/// They may wait a while for the file being viewed, and must not hold the
/// threads Swift's concurrency needs meanwhile.
enum BackgroundReads {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 6
        queue.qualityOfService = .utility
        return queue
    }()

    static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let cancelled = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    // Scrolled away before its turn: don't read at all.
                    if cancelled.isSet { return continuation.resume(throwing: CancellationError()) }
                    continuation.resume(with: Result(catching: body))
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }
}

/// Runs blocking engine calls something on screen waits for. Not on Swift's
/// own threads: there is one per core, and a few calls waiting for a slow
/// server would hold up everything else, cached or not.
enum BlockingReads {
    static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: body)) }
        }
    }
}

/// Set once, from any thread.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
