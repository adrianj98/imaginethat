import AppKit
import AVFoundation

/// Entry in a directory listing.
public struct SubdirectoryEntry: Sendable {
    public let name: String
    public let relativePath: String  // relative to source root
    /// The folder holds a vault, so it opens through unlocking, not by listing it.
    public let isVaultRoot: Bool

    public init(name: String, relativePath: String, isVaultRoot: Bool = false) {
        self.name = name
        self.relativePath = relativePath
        self.isVaultRoot = isVaultRoot
    }
}

public protocol MediaSource: Sendable {
    var rootDisplayName: String { get }

    /// Relative path within this source ("" = root)
    var currentPath: String { get }

    /// Return a child source rooted at the given relative path
    func source(at relativePath: String) -> any MediaSource

    func listMedia() async throws -> [MediaItem]

    /// List subdirectories of currentPath
    func listSubdirectories() async throws -> [SubdirectoryEntry]

    func loadImage(for item: MediaItem) async throws -> NSImage
    func loadThumbnail(for item: MediaItem, size: CGSize) async throws -> NSImage

    /// Create an AVPlayerItem for the given video item (handles streaming/decryption internally)
    func createPlayerItem(for item: MediaItem) throws -> AVPlayerItem

    /// Get the plaintext size of a file
    func fileSize(for item: MediaItem) async throws -> Int64

    /// Stream file content as a sequence of Data chunks.
    func readChunks(for item: MediaItem, chunkSize: Int) -> AsyncThrowingStream<Data, Error>

    /// Default chunk size for streaming reads (256 KB)
    static var defaultChunkSize: Int { get }

    /// Parts of the file held in the network cache, as fractions of its
    /// length (0...1). Empty when the source keeps none.
    func cachedRanges(for item: MediaItem) async -> [ClosedRange<Double>]

    /// Read the start and end of the file into the network cache ahead of
    /// opening it (how the viewer prebuffers the next video). Blocks until
    /// done; does nothing where the file is already on disk.
    func prefetch(_ item: MediaItem) async
}

public extension MediaSource {
    static var defaultChunkSize: Int { 262_144 }

    func cachedRanges(for item: MediaItem) async -> [ClosedRange<Double>] { [] }

    func prefetch(_ item: MediaItem) async {}
}

/// How much of a video `prefetch` reads: enough of the start to play for a
/// while on a typical link, and the end, where many containers keep the index
/// a player needs before it can start.
public enum PrefetchSize {
    public static let head: Int64 = 24 << 20
    public static let tail: Int64 = 2 << 20
}

/// A source whose files can be kept on this Mac on request, so they open and
/// play without the network. What is kept is ciphertext, never plaintext.
public protocol OfflineCaching: MediaSource {
    /// False when caching is unavailable for this source right now.
    var canCache: Bool { get }
    func isCached(_ item: MediaItem) async -> Bool
    /// Fetch the whole file, retrying and resuming on network errors.
    func cache(_ item: MediaItem, onProgress: @escaping @Sendable (Int64, Int64) -> Void) async throws
    func uncache(_ item: MediaItem) async
}

public enum MediaError: LocalizedError {
    case failedToLoadImage(String)
    case failedToSaveImage(String)

    public var errorDescription: String? {
        switch self {
        case .failedToLoadImage(let name): return "Failed to load image: \(name)"
        case .failedToSaveImage(let msg): return "Failed to save image: \(msg)"
        }
    }
}

/// Protocol for media sources that support writing/saving edited images.
public protocol WritableMediaSource: MediaSource {
    /// Replace the original file with edited image data.
    func saveImage(_ imageData: Data, for item: MediaItem) async throws

    /// Save a copy of the edited image alongside the original. Returns the new MediaItem.
    func saveImageCopy(_ imageData: Data, for item: MediaItem, suffix: String) async throws -> MediaItem

    /// Delete the given file
    func deleteItem(_ item: MediaItem) async throws

    /// Move an item to the destination path
    func moveItem(_ item: MediaItem, to destinationPath: String) async throws

    /// Create a directory in currentPath
    func createDirectory(named name: String) async throws

    /// Delete the current directory
    func deleteCurrentDirectory() async throws

    /// Write a sequence of Data chunks to destinationPath within this source.
    func writeChunks<S: AsyncSequence>(_ chunks: S, to destinationPath: String, totalSize: Int64) async throws
        where S.Element == Data

    /// The size of the file at `path` within this source, or nil when there
    /// is none or it can't be told right now.
    func existingFileSize(at path: String) async -> Int64?
}
