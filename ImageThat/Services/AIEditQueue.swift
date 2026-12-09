import CoreGraphics
import Foundation

/// AI edits waiting their turn. The model does one edit at a time and each
/// takes a minute or more, so every edit goes through here: the one whose
/// result the editor shows, and those left to finish in the background, which
/// hand their result to a closure that saves it.
///
/// A waiting photo is kept in memory only, already scaled down to the size
/// the model works at, and is dropped as soon as its edit ends.
@MainActor
public final class AIEditQueue: ObservableObject {
    public static let shared = AIEditQueue()

    public enum State: Equatable, Sendable {
        case waiting
        case running(AIEditor.Progress?)
        case done
        case failed(String)

        public var isActive: Bool {
            switch self {
            case .waiting, .running: return true
            case .done, .failed: return false
            }
        }
    }

    public struct Job: Identifiable, Equatable, Sendable {
        public let id: UUID
        /// The photo's name.
        public let title: String
        public let instruction: String
        public let quality: AIEditor.Quality
        /// The model is also told to keep the photo true to the original.
        public var realistic = false
        /// Its result is saved by the queue rather than shown in the editor.
        public let saves: Bool
        public var state: State = .waiting
    }

    /// Does one edit. The app uses `AIEditor.shared`; tests pass their own.
    public typealias Runner = @Sendable (CGImage, String, AIEditor.Quality,
                                         @escaping @Sendable (AIEditor.Progress) -> Void) async throws -> CGImage

    /// Every edit not yet cleared, oldest first.
    @Published public private(set) var jobs: [Job] = []

    /// Edits waiting or running.
    public var active: [Job] { jobs.filter(\.state.isActive) }
    public var hasWork: Bool { jobs.contains { $0.state.isActive } }

    private struct Work {
        let image: CGImage
        let finish: @MainActor (Result<CGImage, Error>) async -> String?
        let progress: (@MainActor (AIEditor.Progress) -> Void)?
    }

    private var work: [UUID: Work] = [:]
    private var runningID: UUID?
    private var cancelled: Set<UUID> = []
    private var idle: Task<Void, Never>?
    private let run: Runner
    private let stopRunning: @Sendable () -> Void
    private let unload: @Sendable () -> Void
    private let idleSeconds: Double

    /// `idleSeconds`: how long the model stays loaded (several gigabytes)
    /// after the last edit, so that a second edit soon after starts at once.
    public init(run: @escaping Runner = { image, instruction, quality, progress in
                    try await AIEditor.shared.edit(image, instruction: instruction, quality: quality, progress: progress)
                },
                stopRunning: @escaping @Sendable () -> Void = { AIEditor.shared.cancel() },
                unload: @escaping @Sendable () -> Void = { AIEditor.shared.unload() },
                idleSeconds: Double = 90) {
        self.run = run
        self.stopRunning = stopRunning
        self.unload = unload
        self.idleSeconds = idleSeconds
    }

    /// What a saved result's name gains, e.g. "-ai-20261208-190742".
    public nonisolated static func copySuffix(at date: Date = Date()) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        return "-ai-" + format.string(from: date)
    }

    // MARK: - Adding

    /// Adds an edit to run in the background. `save` is given the result and
    /// stores it; if it throws, the edit is listed as failed with its reason.
    @discardableResult
    public func add(title: String, image: CGImage, instruction: String, quality: AIEditor.Quality, realistic: Bool = false,
                    save: @escaping @MainActor (CGImage) async throws -> Void) -> UUID {
        let job = Job(id: UUID(), title: title, instruction: instruction, quality: quality, realistic: realistic, saves: true)
        enqueue(job, Work(image: image, finish: { result in
            do {
                try await save(try result.get())
                return nil
            } catch {
                return error.localizedDescription
            }
        }, progress: nil))
        return job.id
    }

    /// Runs an edit when its turn comes and returns the result, for the editor
    /// to show. Throws `AIEditError.cancelled` after `cancel(id)`. It leaves
    /// the list when it ends.
    public func result(id: UUID = UUID(), title: String, image: CGImage, instruction: String, quality: AIEditor.Quality,
                       realistic: Bool = false, progress: @escaping @MainActor (AIEditor.Progress) -> Void = { _ in }) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            let job = Job(id: id, title: title, instruction: instruction, quality: quality, realistic: realistic, saves: false)
            enqueue(job, Work(image: image, finish: { result in
                continuation.resume(with: result)
                return nil
            }, progress: progress))
        }
    }

    private func enqueue(_ job: Job, _ item: Work) {
        idle?.cancel()
        jobs.append(job)
        work[job.id] = item
        startNext()
    }

    // MARK: - Removing

    /// Takes a waiting edit out of the queue, or stops the one running.
    public func cancel(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), job.state.isActive else { return }
        if runningID == id {
            cancelled.insert(id)
            stopRunning()
            return
        }
        let item = work.removeValue(forKey: id)
        jobs.removeAll { $0.id == id }
        if let item { Task { _ = await item.finish(.failure(AIEditError.cancelled)) } }
    }

    public func cancelAll() {
        for job in active where runningID != job.id { cancel(job.id) }
        if let runningID { cancel(runningID) }
    }

    /// Forgets one finished or failed edit, or all of them.
    public func clear(_ id: UUID? = nil) {
        jobs.removeAll { !$0.state.isActive && (id == nil || $0.id == id) }
    }

    // MARK: - Running

    private func startNext() {
        guard runningID == nil else { return }
        guard let next = jobs.first(where: { $0.state == .waiting }), let item = work[next.id] else {
            unloadWhenIdle()
            return
        }
        runningID = next.id
        set(next.id, .running(nil))
        let run = run, id = next.id
        Task {
            let result: Result<CGImage, Error>
            do {
                let prompt = AIEditor.prompt(for: next.instruction, realistic: next.realistic)
                result = .success(try await run(item.image, prompt, next.quality) { progress in
                    Task { @MainActor [weak self] in self?.report(id, progress) }
                })
            } catch {
                result = .failure(error)
            }
            await finished(id, item, result)
        }
    }

    private func report(_ id: UUID, _ progress: AIEditor.Progress) {
        guard runningID == id else { return }
        set(id, .running(progress))
        work[id]?.progress?(progress)
    }

    private func finished(_ id: UUID, _ item: Work, _ result: Result<CGImage, Error>) async {
        work[id] = nil
        var result = result
        // Stopped, even if the edit got to its end first.
        if cancelled.remove(id) != nil { result = .failure(AIEditError.cancelled) }
        let problem = await item.finish(result)
        runningID = nil

        let keep = jobs.first { $0.id == id }?.saves == true
        if case .failure(let error) = result, (error as? AIEditError) == .cancelled {
            jobs.removeAll { $0.id == id }
        } else if case .failure(let error) = result, keep {
            set(id, .failed(error.localizedDescription))
        } else if let problem {
            set(id, .failed(problem))
        } else if keep, case .success = result {
            set(id, .done)
        } else {
            jobs.removeAll { $0.id == id }
        }
        startNext()
    }

    private func set(_ id: UUID, _ state: State) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].state = state
    }

    private func unloadWhenIdle() {
        idle?.cancel()
        let seconds = idleSeconds, unload = unload
        idle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, !self.hasWork else { return }
            unload()
        }
    }
}
