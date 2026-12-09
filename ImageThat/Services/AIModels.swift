import CLibGocryptfs
import Foundation

/// An optional AI model and what is on disk for it (core/models in Go).
public struct AIModel: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    /// What it is for, in words for the user.
    public let does: String
    public let license: String
    public let licenseURL: String
    /// The host its files come from.
    public let source: String
    /// Download size.
    public let bytes: Int64
    public let installed: Bool
    /// Everything kept for it, part-downloaded files too.
    public let onDisk: Int64
}

/// The optional AI models: which exist, which are installed, and the one
/// download in progress. Nothing is fetched until `download` is called, which
/// only a button the user presses does; listing makes no network request.
@MainActor
public final class AIModelStore: ObservableObject {
    public static let shared = AIModelStore()

    public struct Download: Equatable {
        public let modelID: String
        public var done: Int64 = 0
        public var total: Int64 = 0
        /// A finished file is being checked against its checksum.
        public var checking = false
        public var fraction: Double { total > 0 ? min(Double(done) / Double(total), 1) : 0 }
    }

    @Published public private(set) var models: [AIModel] = []
    @Published public private(set) var download: Download?
    /// Why the last download or removal failed, until the next one starts.
    @Published public var problem: String?

    private let directory: String
    private var job: Int32 = 0
    private var poll: Timer?

    public init(directory: URL = AppPaths.modelsDir) {
        self.directory = directory.path
        refresh()
    }

    public func model(_ id: String) -> AIModel? { models.first { $0.id == id } }

    public func refresh() {
        models = Self.status(in: directory)
    }

    nonisolated static func status(in directory: String) -> [AIModel] {
        guard let out = directory.withCString({ GocryptfsModelsStatus(UnsafeMutablePointer(mutating: $0)) }) else { return [] }
        defer { free(out) }
        return (try? JSONDecoder().decode([AIModel].self, from: Data(String(cString: out).utf8))) ?? []
    }

    /// Where an installed model's file is; nil when it isn't installed.
    public nonisolated func path(of id: String, role: String) -> String? {
        let out = directory.withCString { dir in
            id.withCString { id in
                role.withCString { role in
                    GocryptfsModelPath(UnsafeMutablePointer(mutating: dir), UnsafeMutablePointer(mutating: id),
                                       UnsafeMutablePointer(mutating: role))
                }
            }
        }
        guard let out else { return nil }
        defer { free(out) }
        return String(cString: out)
    }

    /// Starts, or resumes, downloading a model. Call only when the user asked.
    public func startDownload(_ id: String) {
        guard download == nil else { return }
        problem = nil
        let job = GocryptfsJobNew()
        self.job = job
        download = Download(modelID: id, total: model(id)?.bytes ?? 0)
        poll = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.readProgress() }
        }
        let directory = directory
        Task.detached(priority: .utility) {
            let code = directory.withCString { dir in
                id.withCString { GocryptfsModelDownload(job, UnsafeMutablePointer(mutating: dir), UnsafeMutablePointer(mutating: $0)) }
            }
            GocryptfsJobFree(job)
            await self.finished(code)
        }
    }

    /// Stops the download; what was fetched is kept and the next one resumes.
    public func cancelDownload() {
        if download != nil { GocryptfsJobCancel(job) }
    }

    public func remove(_ id: String) {
        guard download?.modelID != id else { return }
        let code = directory.withCString { dir in
            id.withCString { GocryptfsModelRemove(UnsafeMutablePointer(mutating: dir), UnsafeMutablePointer(mutating: $0)) }
        }
        problem = code == 0 ? nil : "The model could not be removed."
        refresh()
    }

    private func readProgress() {
        guard var current = download else { return }
        var done: Int64 = 0, total: Int64 = 0, retries: Int64 = 0
        guard GocryptfsJobProgress(job, &done, &total, &retries) == 0 else { return }
        current.done = done
        if total > 0 { current.total = total }
        current.checking = GocryptfsJobPhase(job) == 1
        download = current
    }

    private func finished(_ code: Int32) {
        poll?.invalidate()
        poll = nil
        download = nil
        problem = Self.message(for: code)
        refresh()
    }

    /// What to tell the user for a download's result; nil when there is
    /// nothing to say (it worked, or they cancelled it).
    public nonisolated static func message(for code: Int32) -> String? {
        switch code {
        case 0, -7: return nil
        case -20: return "There isn't enough free disk space for this model."
        case -21: return "The download didn't match the expected file and was deleted. Try again."
        case -22: return "This model is no longer available from its host."
        case -23: return "This version of ImageThat doesn't know that model."
        default: return "The download stopped. Check the connection and try again; it continues from where it was."
        }
    }
}

extension Int64 {
    /// A size for people, e.g. "5.0 GB".
    var asFileSize: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) }
}
