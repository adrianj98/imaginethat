import AppKit
import AVFoundation
import CLibGocryptfs

/// A place files live, reached through the Go source layer: a folder, a Drive
/// account, a server or a vault inside one of them. Decrypted data stays in
/// memory; nothing here writes it to a file.
public final class GoSource: WritableMediaSource, OfflineCaching {
    public let sourceID: String
    public let rootDisplayName: String
    public let currentPath: String
    public let canCache: Bool
    /// Decrypted data is on show: the "Decrypted in memory only" label.
    public let isVault: Bool

    private let bridge = SourceBridge.shared

    private init(sourceID: String, name: String, currentPath: String, canCache: Bool, isVault: Bool) {
        self.sourceID = sourceID
        self.rootDisplayName = name
        self.currentPath = currentPath
        self.canCache = canCache
        self.isVault = isVault
    }

    /// The only way to get a `GoSource`: `canCache` is read from views, so it
    /// is resolved here, once.
    public static func make(sourceID: String, name: String, currentPath: String = "", isVault: Bool = false) async -> GoSource {
        let canCache = (try? await SourceBridge.shared.canCache(sourceID: sourceID)) ?? false
        return GoSource(sourceID: sourceID, name: name, currentPath: currentPath, canCache: canCache, isVault: isVault)
    }

    public func source(at relativePath: String) -> any MediaSource {
        GoSource(sourceID: sourceID, name: rootDisplayName, currentPath: relativePath, canCache: canCache, isVault: isVault)
    }

    // MARK: Listing

    public func listMedia() async throws -> [MediaItem] {
        try await visibleEntries().compactMap { entry in
            let mediaType: MediaType
            switch entry.kind {
            case .image: mediaType = .image
            case .video: mediaType = .video
            case .dir, .other: return nil
            }
            let url = try itemURL(path: joined(currentPath, entry.name))
            return MediaItem(name: entry.name, url: url, mediaType: mediaType,
                             contentType: entry.contentType.isEmpty ? nil : entry.contentType)
        }
    }

    public func listSubdirectories() async throws -> [SubdirectoryEntry] {
        try await visibleEntries()
            .filter { $0.kind == .dir }
            .map { SubdirectoryEntry(name: $0.name, relativePath: joined(currentPath, $0.name), isVaultRoot: $0.vaultRoot) }
    }

    private func visibleEntries() async throws -> [SourceEntry] {
        try await bridge.list(sourceID: sourceID, path: currentPath)
            .filter { !$0.name.hasPrefix(".") }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Reading

    public func loadImage(for item: MediaItem) async throws -> NSImage {
        var data = Data()
        for try await chunk in readChunks(for: item, chunkSize: Self.defaultChunkSize) {
            data.append(chunk)
        }
        guard let image = NSImage(data: data) else {
            throw MediaError.failedToLoadImage(item.name)
        }
        return image
    }

    public func loadThumbnail(for item: MediaItem, size: CGSize) async throws -> NSImage {
        let maxEdge = Int(max(size.width, size.height) * 2)
        guard let jpeg = try await bridge.thumbnail(sourceID: sourceID, path: path(of: item), maxEdge: maxEdge),
              let image = NSImage(data: jpeg) else {
            throw MediaError.failedToLoadImage(item.name)
        }
        return image
    }

    /// `item.url`'s custom scheme makes AVFoundation ask the resource loader
    /// for bytes, which it reads through `SourceReadAt` into memory.
    public func createPlayerItem(for item: MediaItem) throws -> AVPlayerItem {
        let loader = EncryptedResourceLoader(bridge: rangeReader(for: item), relativePath: path(of: item),
                                             contentType: item.contentType)
        let asset = AVURLAsset(url: item.url)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "com.imagethat.sourceloader"))
        let playerItem = AVPlayerItem(asset: asset)
        // The resource loader's delegate is weak, so the item keeps it alive.
        objc_setAssociatedObject(playerItem, "resourceLoader", loader, .OBJC_ASSOCIATION_RETAIN)
        return playerItem
    }

    /// The blocking reads `EncryptedResourceLoader` makes. The file opens on
    /// the first read and closes when the reader is released.
    public func rangeReader(for item: MediaItem) -> any EncryptedRangeReading {
        SourceFileReader(sourceID: sourceID, path: path(of: item))
    }

    public func fileSize(for item: MediaItem) async throws -> Int64 {
        try await size(at: path(of: item))
    }

    public func readChunks(for item: MediaItem, chunkSize: Int) -> AsyncThrowingStream<Data, Error> {
        let reader = ChunkReader(bridge: bridge, sourceID: sourceID, path: path(of: item), chunkSize: chunkSize)
        return AsyncThrowingStream(unfolding: { try await reader.next() })
    }

    private func size(at path: String) async throws -> Int64 {
        let file = try await bridge.open(sourceID: sourceID, path: path)
        do {
            let size = try await bridge.fileSize(file: file)
            await bridge.closeFile(file)
            return size
        } catch {
            await bridge.closeFile(file)
            throw error
        }
    }

    // MARK: Offline files

    public func cachedRanges(for item: MediaItem) async -> [ClosedRange<Double>] {
        (try? await bridge.cachedRanges(sourceID: sourceID, path: path(of: item))) ?? []
    }

    public func prefetch(_ item: MediaItem) async {
        try? await bridge.prefetch(sourceID: sourceID, path: path(of: item),
                                   head: PrefetchSize.head, tail: PrefetchSize.tail)
    }

    public func isCached(_ item: MediaItem) async -> Bool {
        (try? await bridge.isCached(sourceID: sourceID, path: path(of: item))) ?? false
    }

    public func cache(_ item: MediaItem, onProgress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        let job = try await bridge.cacheStart(sourceID: sourceID, path: path(of: item))
        try await bridge.waitForCache(job: job, onProgress: onProgress)
    }

    public func uncache(_ item: MediaItem) async {
        try? await bridge.uncache(sourceID: sourceID, path: path(of: item))
    }

    // MARK: Writing

    public func saveImage(_ imageData: Data, for item: MediaItem) async throws {
        try await write(to: path(of: item)) { writer in
            try await self.bridge.write(writer: writer, data: imageData)
        }
    }

    public func saveImageCopy(_ imageData: Data, for item: MediaItem, suffix: String) async throws -> MediaItem {
        let original = path(of: item) as NSString
        let base = (original.lastPathComponent as NSString).deletingPathExtension + suffix
        let name = original.pathExtension.isEmpty ? base : base + "." + original.pathExtension
        let directory = original.deletingLastPathComponent
        let newPath = joined(directory, name)
        try await write(to: newPath) { writer in
            try await self.bridge.write(writer: writer, data: imageData)
        }
        return MediaItem(name: name, url: try itemURL(path: newPath), mediaType: item.mediaType, contentType: item.contentType)
    }

    public func writeChunks<S: AsyncSequence>(_ chunks: S, to destinationPath: String, totalSize: Int64) async throws
        where S.Element == Data {
        try await write(to: destinationPath) { writer in
            for try await chunk in chunks {
                try Task.checkCancellation()
                try await self.bridge.write(writer: writer, data: chunk)
            }
        }
    }

    /// Runs `body` with a new writer and commits it, or aborts on any error or
    /// cancellation. Cancelling aborts at once, which also ends a write that is
    /// stalled on the network; `abort` is harmless once the writer has ended.
    private func write(to path: String, _ body: @escaping (Int64) async throws -> Void) async throws {
        let bridge = self.bridge
        let writer = try await bridge.create(sourceID: sourceID, path: path)
        do {
            try await withTaskCancellationHandler {
                try await body(writer)
                try Task.checkCancellation()
                try await bridge.commit(writer: writer)
            } onCancel: {
                Task.detached { await bridge.abort(writer: writer) }
            }
        } catch {
            await bridge.abort(writer: writer)
            throw Task.isCancelled ? CancellationError() : error
        }
    }

    public func deleteItem(_ item: MediaItem) async throws {
        try await bridge.delete(sourceID: sourceID, path: path(of: item))
    }

    public func moveItem(_ item: MediaItem, to destinationPath: String) async throws {
        let from = path(of: item)
        try await bridge.rename(sourceID: sourceID, from: from,
                                to: joined(destinationPath, (from as NSString).lastPathComponent))
    }

    public func createDirectory(named name: String) async throws {
        try await bridge.mkdir(sourceID: sourceID, path: joined(currentPath, name))
    }

    public func deleteCurrentDirectory() async throws {
        try await bridge.delete(sourceID: sourceID, path: currentPath)
    }

    public func existingFileSize(at path: String) async -> Int64? {
        try? await size(at: path)
    }

    // MARK: Paths

    /// `imagethat-source://<sourceID>/<path>`
    private func itemURL(path: String) throws -> URL {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        guard let url = URL(string: "imagethat-source://\(sourceID)/\(encoded)") else {
            throw MediaError.failedToLoadImage(path)
        }
        return url
    }

    /// The item's path in this source.
    public func path(of item: MediaItem) -> String {
        String(item.url.path.dropFirst())
    }

    private func joined(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : directory + "/" + name
    }
}

/// One file for `EncryptedResourceLoader`. It opens on the first read, on the
/// loader's background thread, and closes when the loader and every read in
/// flight have let go of it.
private final class SourceFileReader: EncryptedRangeReading, @unchecked Sendable {
    private let sourceID: String
    private let path: String
    private let lock = NSLock()
    private var file: Int64?

    init(sourceID: String, path: String) {
        self.sourceID = sourceID
        self.path = path
    }

    deinit {
        guard let file else { return }
        DispatchQueue.global(qos: .utility).async { SourceCloseFile(file) }
    }

    func readRange(path: String, offset: Int64, length: Int32) throws -> Data {
        try SourceBridge.readAtBlocking(file: try openedFile(), offset: offset, length: Int(length))
    }

    func fileSize(path: String) throws -> Int64 {
        try SourceBridge.fileSizeBlocking(file: try openedFile())
    }

    private func openedFile() throws -> Int64 {
        try lock.withLock {
            if let file { return file }
            let opened = try SourceBridge.openBlocking(sourceID: sourceID, path: path)
            file = opened
            return opened
        }
    }
}

/// One read of a file, a chunk per call. Being pull-based, it reads no further
/// ahead than its consumer, so a large file does not pile up in memory, and
/// dropping it closes the file however the read ended.
private final class ChunkReader: @unchecked Sendable {
    private let bridge: SourceBridge
    private let sourceID: String
    private let path: String
    private let chunkSize: Int

    private var file: Int64?
    private var size: Int64 = 0
    private var offset: Int64 = 0

    init(bridge: SourceBridge, sourceID: String, path: String, chunkSize: Int) {
        self.bridge = bridge
        self.sourceID = sourceID
        self.path = path
        self.chunkSize = chunkSize
    }

    deinit {
        guard let file else { return }
        let bridge = self.bridge
        Task.detached { await bridge.closeFile(file) }
    }

    func next() async throws -> Data? {
        try Task.checkCancellation()
        let file = try await openedFile()
        guard offset < size else { return nil }
        let chunk = try await bridge.readAt(file: file, offset: offset, length: Int(min(Int64(chunkSize), size - offset)))
        guard !chunk.isEmpty else { return nil }
        offset += Int64(chunk.count)
        return chunk
    }

    private func openedFile() async throws -> Int64 {
        if let file { return file }
        let opened = try await bridge.open(sourceID: sourceID, path: path)
        file = opened
        size = try await bridge.fileSize(file: opened)
        return opened
    }
}
