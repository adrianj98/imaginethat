import CryptoKit
import Foundation

/// One place whose folders hold tag files: a vault, or this Mac's plain folders.
public struct TagPlace: Sendable {
    /// The vault's path or URL; `localKey` for plain folders.
    public let key: String
    public let name: String
    /// Seals the vault's index. A vault without one keeps its index in memory.
    public let bridge: GocryptfsBridge?
    /// The source showing a folder of this place.
    public let open: @Sendable (_ folder: String) -> any FileTagStore

    public static let localKey = "local"
    public var isLocal: Bool { key == Self.localKey }

    public init(key: String, name: String, bridge: GocryptfsBridge?,
                open: @escaping @Sendable (_ folder: String) -> any FileTagStore) {
        self.key = key
        self.name = name
        self.bridge = bridge
        self.open = open
    }

    /// Plain folders are known by their full path.
    public static let local = TagPlace(key: localKey, name: "This Mac", bridge: nil) {
        FolderSource(rootURL: URL(fileURLWithPath: $0))
    }

    public static func localFolder(_ url: URL) -> String { url.standardizedFileURL.path }

    func child(_ entry: SubdirectoryEntry, of folder: String) -> String {
        isLocal ? (folder as NSString).appendingPathComponent(entry.name) : entry.relativePath
    }
}

/// A label and how many files have it.
public struct LabelCount: Identifiable, Equatable, Sendable {
    public let name: String
    public let count: Int
    public var id: String { name.lowercased() }
}

/// The scores and labels of every folder seen, gathered from the tag files in
/// the folders. Those files stay the truth: this can be thrown away and is
/// then built again.
public struct TagIndex: Equatable, Sendable {
    public typealias Folders = [String: [String: FileTags]]
    /// By place key, folder and file name.
    public private(set) var places: [String: Folders] = [:]

    public init() {}

    /// Returns whether that changed anything.
    @discardableResult
    public mutating func set(_ files: [String: FileTags], in folder: String, of place: String) -> Bool {
        let new = files.isEmpty ? nil : files
        guard places[place]?[folder] != new else { return false }
        places[place, default: [:]][folder] = new
        return true
    }

    /// Adds folders saved earlier; what is known already is newer.
    public mutating func restore(_ folders: Folders, of place: String) {
        places[place, default: [:]].merge(folders) { known, _ in known }
    }

    public mutating func removePlace(_ place: String) { places[place] = nil }

    /// Drops the folders under `root` that `keep` turns down.
    @discardableResult
    public mutating func prune(_ place: String, under root: String, keep: (String) -> Bool) -> Bool {
        guard let folders = places[place] else { return false }
        let kept = folders.filter { !Self.isInside($0.key, root) || keep($0.key) }
        places[place] = kept
        return kept.count != folders.count
    }

    public static func isInside(_ folder: String, _ root: String) -> Bool {
        root.isEmpty || folder == root || folder.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Most used first. Spellings differing only in case are one label.
    public var labels: [LabelCount] {
        var counts: [String: (name: String, count: Int)] = [:]
        for tags in places.values.flatMap(\.values).flatMap(\.values) {
            for label in Set(tags.labels) {
                counts[label.lowercased(), default: (label, 0)].count += 1
            }
        }
        return counts.values.map { LabelCount(name: $0.name, count: $0.count) }.sorted {
            $0.count != $1.count ? $0.count > $1.count
                : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    public var scoredCount: Int {
        places.values.flatMap(\.values).flatMap(\.values).filter { $0.score > 0 }.count
    }

    /// The folders with files the filter allows, and those files' tags.
    public func matches(_ filter: TagFilter) -> [(place: String, folder: String, files: [String: FileTags])] {
        places.flatMap { place, folders in
            folders.compactMap { folder, files in
                let found = files.filter { filter.allows($0.value) }
                return found.isEmpty ? nil : (place, folder, found)
            }
        }
        .sorted { ($0.place, $0.folder) < ($1.place, $1.folder) }
    }
}

/// Keeps each place's index on disk. A vault's is encrypted with the vault's
/// own key, like its thumbnails, and can only be read once it is unlocked.
public enum TagIndexStore {
    private struct Saved: Codable {
        var version = 1
        var folders: TagIndex.Folders
    }

    static func file(for place: TagPlace, in dir: URL) -> URL {
        if place.isLocal { return dir.appendingPathComponent("local.json") }
        let hash = SHA256.hash(data: Data(place.key.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(hash).sealed")
    }

    /// Nil when there is none, or it can't be read; a scan makes a new one.
    public static func load(_ place: TagPlace, from dir: URL = AppPaths.tagIndex) -> TagIndex.Folders? {
        guard var data = try? Data(contentsOf: file(for: place, in: dir)) else { return nil }
        if !place.isLocal {
            guard let opened = try? place.bridge?.decryptData(data) else { return nil }
            data = opened
        }
        return try? JSONDecoder().decode(Saved.self, from: data).folders
    }

    public static func save(_ folders: TagIndex.Folders, of place: TagPlace, to dir: URL = AppPaths.tagIndex) throws {
        var data = try JSONEncoder().encode(Saved(folders: folders))
        if !place.isLocal {
            // Without the vault's key nothing of it may reach the disk.
            guard let bridge = place.bridge else { return }
            data = try bridge.encryptData(data)
        }
        try data.write(to: file(for: place, in: dir), options: .atomic)
    }

    public static func remove(_ place: TagPlace, from dir: URL = AppPaths.tagIndex) {
        try? FileManager.default.removeItem(at: file(for: place, in: dir))
    }
}

/// Reads the tag files of a folder and everything below it.
public enum TagScan {
    /// Far more folders than a photo library has; stops a scan of a whole disk.
    static let maxFolders = 20_000

    /// Hands every folder's tags to `found`. Returns whether a folder is known
    /// to still exist, or nil when the scan was stopped: a folder that couldn't
    /// be read says nothing about what is in it.
    public static func run(_ place: TagPlace, root: String,
                           found: @Sendable (_ folder: String, _ files: [String: FileTags]) async -> Void
    ) async -> (@Sendable (String) -> Bool)? {
        var waiting = [root]
        var seen = Set<String>()
        var unread: [String] = []
        while let folder = waiting.popLast() {
            if Task.isCancelled || seen.count >= maxFolders { return nil }
            let store = place.open(folder)
            do {
                let tags = try await store.loadTags(in: store.currentPath)
                // A lookup that fails looks like "no tags", but then listing
                // the folder fails too.
                let children = try await store.listSubdirectories()
                seen.insert(folder)
                await found(folder, tags.files)
                waiting += children.map { place.child($0, of: folder) }
            } catch {
                unread.append(folder)
            }
        }
        let read = seen, failed = unread
        return { folder in read.contains(folder) || failed.contains { TagIndex.isInside(folder, $0) } }
    }
}
