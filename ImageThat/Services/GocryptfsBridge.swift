import Foundation
import CLibGocryptfs

/// The engine calls Settings makes on the caches that every source shares.
/// Everything else goes through `SourceBridge`.
public enum GocryptfsError: LocalizedError {
    case deleteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .deleteFailed(let msg): return "Failed to delete: \(msg)"
        }
    }

    /// Describes a non-zero return code of the cache exports (see libgocryptfs.h).
    static func describe(_ rc: Int32) -> String {
        switch rc {
        case -1: return "vault is locked or read-only"
        case -2: return "not found"
        case -3: return "invalid path"
        case -4: return "already exists"
        case -5: return "storage error"
        default: return "error code \(rc)"
        }
    }
}

/// The previews the engine keeps on disk, sealed with each vault's own key.
public enum GocryptfsThumbnails {
    /// Delete every persisted preview under `diskDir`, for every vault.
    public static func clearCache(at diskDir: URL) throws {
        let rc = diskDir.path.withCString { ptr in
            GocryptfsThumbCacheClear(UnsafeMutablePointer(mutating: ptr))
        }
        guard rc == 0 else { throw GocryptfsError.deleteFailed("thumbnail cache: " + GocryptfsError.describe(rc)) }
    }

    /// Bytes persisted under `diskDir`.
    public static func cacheSize(at diskDir: URL) -> Int64 {
        diskDir.path.withCString { ptr in
            GocryptfsThumbCacheSize(UnsafeMutablePointer(mutating: ptr))
        }
    }
}

/// The engine's network cache: the ciphertext every network source (Google
/// Drive, imagethat-web servers, vaults on SMB/NFS mounts) has read, in one
/// directory with one size limit. Files kept for offline use are never evicted.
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

    /// Hands the limit to the engine, which evicts down to it. Launch passes
    /// it to `SourceConfigureCache`; this is for a change in Settings.
    private static func applyLimit() {
        let limit = maxBytes > 0 ? maxBytes : Int64.max
        _ = directory.path.withCString { GocryptfsNetworkCacheLimit(UnsafeMutablePointer(mutating: $0), limit) }
    }

    public static func size() -> Int64 {
        directory.path.withCString { GocryptfsNetworkCacheSize(UnsafeMutablePointer(mutating: $0)) }
    }

    public static func clear() throws {
        let rc = directory.path.withCString { GocryptfsNetworkCacheClear(UnsafeMutablePointer(mutating: $0)) }
        guard rc == 0 else { throw GocryptfsError.deleteFailed("network cache: " + GocryptfsError.describe(rc)) }
    }
}
