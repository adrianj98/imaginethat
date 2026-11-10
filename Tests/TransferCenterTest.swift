import Combine
import Foundation
import ImageThatCore

/// The Copies window's model over Go's copy batches: it draws what Go reports
/// and passes Cancel, Retry Failed and Clear Finished through.
enum TransferCenterTest {
    /// Stands in for the bridge: records calls, and publishes what a test sends.
    private final class FakeBridge: CopyBatchBridge, @unchecked Sendable {
        let statuses = CurrentValueSubject<[BatchStatus], Never>([])
        private let lock = NSLock()
        private var log: [String] = []
        var started: [[CopyItem]] = []
        var refuseRetry = false

        var calls: [String] { lock.withLock { log } }
        private func record(_ call: String) { lock.withLock { log.append(call) } }

        var batchUpdates: AnyPublisher<[BatchStatus], Never> { statuses.eraseToAnyPublisher() }

        func copyStart(items: [CopyItem]) async throws -> String {
            lock.withLock { started.append(items) }
            record("start")
            return "batch-\(lock.withLock { started.count })"
        }
        func batchCancel(id: String) async { record("cancel \(id)") }
        func cancelAll() async { record("cancelAll") }
        func retryFailed(id: String) async throws {
            record("retry \(id)")
            if lock.withLock({ refuseRetry }) { throw SourceError(code: "", message: "source: batch \(id) is still running") }
        }
        func clearFinished() async { record("clearFinished") }
    }

    private struct Item: Encodable {
        var FromSource = "src", FromPath = "in/a.jpg", ToSource = "dst", ToPath = "photos/a.jpg"
        var State = "queued"
        var Done: Int64 = 0, Total: Int64 = 0, Retries: Int64 = 0
        var ErrorCode = "", Error = ""
    }

    private struct Batch: Encodable {
        var ID: String
        var Items: [Item]
        var Finished: Bool
    }

    /// A BatchStatus as Go sends it.
    private static func status(_ id: String, finished: Bool, _ items: [Item]) -> BatchStatus {
        let json = try! JSONEncoder().encode(Batch(ID: id, Items: items, Finished: finished))
        return try! JSONDecoder().decode(BatchStatus.self, from: json)
    }

    @MainActor
    private static func settle(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @MainActor
    static func run(_ check: (String, Bool, String) -> Void) async {
        print("\n--- Copy Batches ---")
        let bridge = FakeBridge()
        let center = TransferCenter(bridge: bridge)

        // Starting a batch hands its items to Go and names its destination.
        let item = CopyItem(fromSource: "src", fromPath: "in/a.jpg", toSource: "dst", toPath: "photos/a.jpg")
        let finishes = Counter()
        let id = try? await center.start(items: [item, item], destination: "Photos") { _ in finishes.bump() }
        check("starting a batch calls through to Go", bridge.started == [[item, item]] && id == "batch-1", "\(bridge.calls)")

        // A running batch maps onto the window's rows.
        bridge.statuses.send([status("batch-1", finished: false, [
            Item(State: "running", Done: 40, Total: 100, Retries: 2),
            Item(ToPath: "photos/b.jpg", State: "queued"),
        ])])
        var shown = await settle { center.batches.first?.files.first?.state == .copying }
        let running = center.batches.first
        check("a Go batch shows as one batch", center.batches.count == 1 && running?.id == "batch-1", "\(center.batches.count)")
        check("a batch's files are named from where they go", running?.files.map(\.name) == ["a.jpg", "b.jpg"],
              "\(running?.files.map(\.name) ?? [])")
        check("a running file shows its progress and retries",
              shown && running?.files[0].done == 40 && running?.files[0].total == 100 && running?.files[0].retries == 2, "")
        check("a running file has a start time", running?.files[0].startTime != nil, "")
        check("the batch is titled with its destination", running?.title == "2 files to Photos", running?.title ?? "")
        check("an unfinished batch is running", running?.isRunning == true && center.hasRunningCopies, "")
        check("a running batch has not reported its finish", finishes.count == 0, "\(finishes.count)")

        // Cancel passes through to Go.
        center.cancel("batch-1")
        shown = await settle { bridge.calls.contains("cancel batch-1") }
        check("Cancel calls through to Go", shown, "\(bridge.calls)")

        // A finished batch: each state as Go reports it.
        bridge.statuses.send([status("batch-1", finished: true, [
            Item(State: "done", Done: 100, Total: 100),
            Item(ToPath: "photos/b.jpg", State: "failed", Retries: 3, ErrorCode: "exists", Error: "b.jpg is already there"),
        ]), status("batch-0", finished: true, [
            Item(ToPath: "x/c.jpg", State: "skipped", Done: 5, Total: 5),
            Item(ToPath: "x/d.jpg", State: "cancelled"),
        ])])
        shown = await settle { !center.hasRunningCopies }
        let done = center.batches.first { $0.id == "batch-1" }
        check("hasRunningCopies follows Finished", shown, "")
        check("a finished batch isn't running", done?.isRunning == false, "")
        check("a failure says why", done?.files[1].state == .failed("b.jpg is already there"), "\(String(describing: done?.files[1].state))")
        check("a failure keeps its retries", done?.files[1].retries == 3, "")
        check("a finished batch counts its files", done?.summary == "1 of 2 copied · 1 failed", done?.summary ?? "")
        // Go lists oldest first.
        check("newest batches come first", center.batches.map(\.id) == ["batch-0", "batch-1"], "\(center.batches.map(\.id))")
        let other = center.batches.first { $0.id == "batch-0" }
        check("skipped and cancelled files map", other?.files.map(\.state) == [.skipped, .cancelled], "")
        check("a skipped file says so", other?.summary.contains("1 already there") == true, other?.summary ?? "")
        check("a finished batch reports its finish once", finishes.count == 1, "\(finishes.count)")

        // Retry Failed passes through, and the rerun reports its finish too.
        center.retryFailed("batch-1")
        shown = await settle { bridge.calls.contains("retry batch-1") }
        check("Retry Failed calls through to Go", shown, "\(bridge.calls)")
        bridge.statuses.send([status("batch-1", finished: false, [Item(State: "done"), Item(State: "running")])])
        _ = await settle { center.hasRunningCopies }
        check("a retried batch runs again", center.hasRunningCopies, "")
        bridge.statuses.send([status("batch-1", finished: true, [Item(State: "done"), Item(State: "done")])])
        shown = await settle { finishes.count == 2 }
        check("a retry reports its finish too", shown, "\(finishes.count)")
        check("a retried batch keeps its destination", center.batches.first?.title == "2 files to Photos",
              center.batches.first?.title ?? "")

        // A refused retry is reported, not dropped.
        check("no error before a retry is refused", center.lastError == nil, center.lastError ?? "")
        bridge.refuseRetry = true
        center.retryFailed("batch-1")
        shown = await settle { center.lastError != nil }
        check("a refused Retry Failed reports why", shown && center.lastError == "source: batch batch-1 is still running",
              center.lastError ?? "nothing")
        bridge.refuseRetry = false

        // A batch that finished before its start returned still reports.
        bridge.statuses.send([status("batch-2", finished: true, [Item(State: "done")])])
        _ = await settle { center.batches.contains { $0.id == "batch-2" } }
        let early = Counter()
        _ = try? await center.start(items: [item], destination: "Fast") { _ in early.bump() }
        check("a batch already finished at start reports its finish", early.count == 1, "\(early.count)")

        // Cancel All and Clear Finished pass through.
        await center.cancelAll()
        center.clearFinished()
        shown = await settle { bridge.calls.contains("clearFinished") }
        check("Cancel All calls through to Go", bridge.calls.contains("cancelAll"), "\(bridge.calls)")
        check("Clear Finished calls through to Go", shown, "\(bridge.calls)")
        bridge.statuses.send([])
        shown = await settle { center.batches.isEmpty }
        check("the window shows what Go lists", shown, "\(center.batches.count) left")
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func bump() { lock.withLock { value += 1 } }
    }
}
