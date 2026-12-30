import AppKit
import AVFoundation

/// The files with a label or score, from any number of folders and vaults,
/// listed as one. Each file is still read, changed and cached by the source of
/// its own folder: see `home(of:)`.
public final class TagResultsSource: MediaSource, @unchecked Sendable {
    public struct Folder: Sendable {
        let source: any FileTagStore
        let files: [String: FileTags]
        public init(source: any FileTagStore, files: [String: FileTags]) {
            self.source = source
            self.files = files
        }
    }

    public let filter: TagFilter
    private let folders: [Folder]
    private let lock = NSLock()
    private var homes: [URL: Int] = [:]
    private var found: [URL: FileTags] = [:]
    private var missing = 0
    private var fresh: [Int: [String: FileTags]] = [:]

    public init(filter: TagFilter, folders: [Folder]) {
        self.filter = filter
        self.folders = folders
    }

    public var rootDisplayName: String {
        let stars = filter.minScore > 0 ? String(repeating: "★", count: filter.minScore) + (filter.minScore < 5 ? "+" : "") : nil
        return [filter.label, stars].compactMap { $0 }.joined(separator: " ")
    }
    public var currentPath: String { "" }
    public func source(at relativePath: String) -> any MediaSource { self }
    public func listSubdirectories() async throws -> [SubdirectoryEntry] { [] }

    /// What the listing read from the folders' own tag files.
    public var freshTags: [(store: any FileTagStore, files: [String: FileTags])] {
        lock.withLock { fresh.map { (folders[$0.key].source, $0.value) } }
    }

    /// Tags of the files listed.
    public var tags: [URL: FileTags] { lock.withLock { found } }
    /// Folders the last listing couldn't read, so their files are left out.
    public var unreachableFolders: Int { lock.withLock { missing } }

    public func home(of item: MediaItem) -> (any FileTagStore)? {
        lock.withLock { homes[item.url].map { folders[$0].source } }
    }

    /// Takes in a file made beside `existing`, such as an edited copy.
    public func adopt(_ item: MediaItem, besides existing: MediaItem) -> MediaItem {
        lock.withLock {
            guard let home = homes[existing.url] else { return item }
            let item = Self.marked(item, home)
            homes[item.url] = home
            return item
        }
    }

    /// Vault files are named by their path in the vault, which two vaults can
    /// share. The mark tells them apart, and leaves `url.path` as it was.
    private static func marked(_ item: MediaItem, _ folder: Int) -> MediaItem {
        guard !item.url.isFileURL,
              var parts = URLComponents(url: item.url, resolvingAgainstBaseURL: false) else { return item }
        parts.fragment = String(folder)
        return MediaItem(id: item.id, name: item.name, url: parts.url ?? item.url, mediaType: item.mediaType)
    }

    /// Lists the folders and reads their tag files, which decide over the
    /// index: a label removed or a file deleted elsewhere drops out.
    public func listMedia() async throws -> [MediaItem] {
        var listed: [Int: [MediaItem]] = [:]
        var fresh: [Int: [String: FileTags]] = [:]
        var failed = 0
        await withTaskGroup(of: (Int, [String: FileTags]?, [MediaItem]?).self) { group in
            var next = 0
            func add() {
                guard next < folders.count else { return }
                let i = next, folder = folders[i]
                next += 1
                group.addTask(priority: .userInitiated) {
                    let read = try? await folder.source.loadTags(in: folder.source.currentPath)
                    // Tags that couldn't be read look like none, but then the
                    // listing fails too.
                    let items = try? await folder.source.listMedia()
                    return (i, read?.files, items?.map { Self.marked($0, i) })
                }
            }
            for _ in 0..<6 { add() }
            for await (i, tags, items) in group {
                if let items { listed[i] = items } else { failed += 1 }
                if items != nil, let tags { fresh[i] = tags }
                add()
            }
        }
        var homes: [URL: Int] = [:], found: [URL: FileTags] = [:], all: [MediaItem] = []
        for i in folders.indices {
            let tags = fresh[i] ?? folders[i].files
            for item in listed[i] ?? [] {
                guard let own = tags[item.name], filter.allows(own) else { continue }
                homes[item.url] = i
                found[item.url] = own
                all.append(item)
            }
        }
        lock.withLock { (self.homes, self.found, self.missing, self.fresh) = (homes, found, failed, fresh) }
        return all
    }

    // MARK: - One file: its own source does it

    private func needHome(_ item: MediaItem) throws -> any FileTagStore {
        guard let home = home(of: item) else { throw MediaError.failedToLoadImage(item.name) }
        return home
    }

    public func loadImage(for item: MediaItem) async throws -> NSImage { try await needHome(item).loadImage(for: item) }
    public func loadThumbnail(for item: MediaItem, size: CGSize) async throws -> NSImage {
        try await needHome(item).loadThumbnail(for: item, size: size)
    }
    public func createPlayerItem(for item: MediaItem) throws -> AVPlayerItem { try needHome(item).createPlayerItem(for: item) }
    public func fileSize(for item: MediaItem) async throws -> Int64 { try await needHome(item).fileSize(for: item) }
}
