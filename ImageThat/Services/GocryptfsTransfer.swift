import Foundation
import CLibGocryptfs

/// One fault-tolerant copy or cache fetch in the Go engine (the GocryptfsJob*
/// exports). Reads that fail transiently are retried with backoff and resume
/// where they stopped; the result appears only once complete.
public final class GocryptfsJob: @unchecked Sendable {
    private let id: Int32

    public init() {
        id = GocryptfsJobNew()
    }

    deinit {
        GocryptfsJobFree(id)
    }

    public func cancel() {
        GocryptfsJobCancel(id)
    }

    /// Bytes done and total for the current file, and retries so far.
    public var progress: (done: Int64, total: Int64, retries: Int64) {
        var done: Int64 = 0, total: Int64 = 0, retries: Int64 = 0
        _ = GocryptfsJobProgress(id, &done, &total, &retries)
        return (done, total, retries)
    }

    /// What the job's copy is doing: checking the copy against its source
    /// rather than copying.
    public var isVerifying: Bool { GocryptfsJobPhase(id) == 1 }

    /// Runs a blocking engine call off the cooperative pool, reporting
    /// bytes done, total, retries and whether it is verifying, every 200 ms.
    /// Cancelling the Swift task cancels the job. Returns the call's
    /// non-negative result; a negative one is thrown, except where
    /// `failure` turns it into a more specific error.
    @discardableResult
    fileprivate func run(_ call: @escaping @Sendable (Int32) -> Int32,
                         onProgress: (@Sendable (Int64, Int64, Int64, Bool) -> Void)?,
                         failure: (Int32) -> Error? = { _ in nil }) async throws -> Int32 {
        let poller = Task { [weak self] in
            while !Task.isCancelled, let self {
                let p = self.progress
                onProgress?(p.done, p.total, p.retries, self.isVerifying)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { poller.cancel() }
        let jobID = id
        let rc = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: call(jobID)) }
            }
        } onCancel: {
            self.cancel()
        }
        let p = progress
        onProgress?(p.done, p.total, p.retries, false)
        if rc >= 0 { return rc }
        if rc == -7 { throw CancellationError() }
        throw failure(rc) ?? GocryptfsError.writeFailed(GocryptfsBridge.describeWriteCode(rc))
    }
}

/// One end of a copy, as the Go engine names it. Every copy in the app runs
/// in the engine (GocryptfsCopy): it retries and resumes through network
/// trouble, commits only a whole file, checks the copy against its source,
/// and skips a file that is already there.
public enum CopyEndpoint: Sendable {
    /// A plain file on this Mac (source only).
    case file(URL)
    /// A path under a plain folder on this Mac (destination only).
    case dir(root: URL, path: String)
    /// A path in an open vault: local, Drive or client-decrypt server.
    case vault(GocryptfsBridge, String)
    /// A plain Google Drive file (source only).
    case drive(handle: Int32, fileID: String)
    /// A path under a plain Google Drive folder (destination only).
    case driveFolder(handle: Int32, rootID: String, path: String)
    /// A path in a vault on a server-decrypt server, unlocked through the
    /// server connection's engine handle.
    case server(handle: Int32, vaultID: String, path: String)

    /// The path the file has at this end, for messages.
    public var path: String {
        switch self {
        case .file(let url): return url.path
        case .dir(_, let path), .vault(_, let path), .driveFolder(_, _, let path), .server(_, _, let path): return path
        case .drive(_, let fileID): return fileID
        }
    }

    var specJSON: String {
        let spec: [String: Any]
        switch self {
        case .file(let url): spec = ["kind": "file", "path": url.path]
        case .dir(let root, let path): spec = ["kind": "dir", "root": root.path, "path": path]
        case .vault(let bridge, let path): spec = ["kind": "vault", "session": Int(bridge.sessionID), "path": path]
        case .drive(let handle, let fileID): spec = ["kind": "drive", "handle": Int(handle), "fileID": fileID]
        case .driveFolder(let handle, let rootID, let path):
            spec = ["kind": "drive", "handle": Int(handle), "rootID": rootID, "path": path]
        case .server(let handle, let vaultID, let path):
            spec = ["kind": "server", "handle": Int(handle), "vaultID": vaultID, "path": path]
        }
        let data = (try? JSONSerialization.data(withJSONObject: spec)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Copies and the remote file cache, in the Go engine.
public enum GocryptfsTransfer {
    /// Copies one file from `source` to `dest` in the Go engine. Returns
    /// true when an identical file was already at `dest` and was left alone.
    /// A different file there throws `TransferConflict`.
    @discardableResult
    public static func copy(from source: CopyEndpoint, to dest: CopyEndpoint,
                            onProgress: (@Sendable (Int64, Int64, Int64, Bool) -> Void)? = nil) async throws -> Bool {
        let src = source.specJSON, dst = dest.specJSON
        let name = (dest.path as NSString).lastPathComponent
        let rc = try await GocryptfsJob().run({ job in
            src.withCString { s in
                dst.withCString { d in
                    GocryptfsCopy(job, UnsafeMutablePointer(mutating: s), UnsafeMutablePointer(mutating: d))
                }
            }
        }, onProgress: onProgress, failure: { rc in
            rc == -12 ? TransferConflict(name: name) : nil
        })
        return rc == 1
    }

    /// Keep a file available locally. A remote session opened with a cache
    /// stores its ciphertext on disk; a Drive session pins the file's
    /// ciphertext in the Drive cache, where eviction leaves it alone.
    public static func cacheFile(session: Int32, path: String,
                                 onProgress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws {
        try await GocryptfsJob().run({ job in
            path.withCString { p in GocryptfsCacheFile(job, session, UnsafeMutablePointer(mutating: p)) }
        }, onProgress: onProgress.map { report in { done, total, _, _ in report(done, total) } })
    }

    /// Whether the network cache holds the whole file.
    public static func isCached(session: Int32, path: String) -> Bool {
        path.withCString { p in GocryptfsIsCached(session, UnsafeMutablePointer(mutating: p)) == 1 }
    }

    public static func uncache(session: Int32, path: String) {
        _ = path.withCString { p in GocryptfsUncache(session, UnsafeMutablePointer(mutating: p)) }
    }
}

/// The engine's network cache: the ciphertext every network transport (Google
/// Drive, imagethat-web servers, vaults on SMB/NFS mounts) has read, in one
/// directory with one size limit. Files pinned with
/// `GocryptfsTransfer.cacheFile` are never evicted.
public enum GocryptfsNetworkCache {
    public static let directory = AppPaths.networkCache

    private static let defaultMaxBytes: Int64 = 10 * 1_073_741_824  // 10 GB
    private static let maxBytesKey = "networkCacheMaxBytes"

    /// The limit chosen in Settings; 0 means unlimited.
    public static var maxBytes: Int64 {
        get { AppSettings.shared.int64(forKey: maxBytesKey) ?? defaultMaxBytes }
        set {
            AppSettings.shared.set(newValue, forKey: maxBytesKey)
            applyLimit()
        }
    }

    /// Hands the limit to the engine, which evicts down to it. Call it before
    /// the first vault opens; the engine does not remember it.
    public static func applyLimit() {
        let limit = maxBytes > 0 ? maxBytes : Int64.max
        _ = directory.path.withCString { GocryptfsNetworkCacheLimit(UnsafeMutablePointer(mutating: $0), limit) }
    }

    public static func size() -> Int64 {
        directory.path.withCString { GocryptfsNetworkCacheSize(UnsafeMutablePointer(mutating: $0)) }
    }

    public static func clear() throws {
        let rc = directory.path.withCString { GocryptfsNetworkCacheClear(UnsafeMutablePointer(mutating: $0)) }
        guard rc == 0 else { throw GocryptfsError.deleteFailed("network cache: " + GocryptfsBridge.describeWriteCode(rc)) }
    }
}
