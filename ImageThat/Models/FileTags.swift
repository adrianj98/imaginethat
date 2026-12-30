import Foundation

/// The user's own score and labels for one file.
public struct FileTags: Codable, Equatable, Sendable {
    /// 1…5 stars; 0 = none.
    public var score = 0
    public var labels: [String] = []

    public var isEmpty: Bool { score == 0 && labels.isEmpty }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        score = min(max(try c.decodeIfPresent(Int.self, forKey: .score) ?? 0, 0), 5)
        labels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
    }

    public func has(_ label: String) -> Bool {
        labels.contains { $0.caseInsensitiveCompare(label) == .orderedSame }
    }
}

/// The tags of every file in a folder, by name: a hidden file in that folder,
/// so in a vault it is encrypted like the rest.
public struct FolderTags: Codable, Equatable, Sendable {
    public static let fileName = ".imagethat-tags.json"

    public var version = 1
    public var files: [String: FileTags] = [:]

    public init() {}
}

/// A source that can keep tags in its folders. `folder` is a path as
/// `WritableMediaSource.moveItem` takes it.
public protocol FileTagStore: MediaSource {
    /// Nil when there is none, or it couldn't be looked up.
    func readTagFile(in folder: String) async throws -> Data?
    /// Not `replacing` must fail when there is one already: it may have been
    /// there but out of reach when it was read.
    func writeTagFile(_ data: Data, in folder: String, replacing: Bool) async throws
}

extension FileTagStore {
    public func loadTags(in folder: String) async throws -> FolderTags {
        guard let data = try await readTagFile(in: folder) else { return FolderTags() }
        return try JSONDecoder().decode(FolderTags.self, from: data)
    }

    /// Changes one file's tags and returns them as saved. One that can't be
    /// read is never written over.
    @discardableResult
    public func updateTags(of name: String, in folder: String, _ change: (inout FileTags) -> Void) async throws -> FileTags {
        let data = try await readTagFile(in: folder)
        var all = try data.map { try JSONDecoder().decode(FolderTags.self, from: $0) } ?? FolderTags()
        var tags = all.files[name] ?? FileTags()
        let before = tags
        change(&tags)
        guard tags != before else { return tags }
        all.files[name] = tags.isEmpty ? nil : tags
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try await writeTagFile(encoder.encode(all), in: folder, replacing: data != nil)
        return tags
    }
}

/// Which files the grid and the viewer's arrows show.
public struct TagFilter: Equatable, Sendable {
    public var minScore = 0
    public var label: String?

    public var isOn: Bool { minScore > 0 || label != nil }

    public init(minScore: Int = 0, label: String? = nil) {
        self.minScore = minScore
        self.label = label
    }

    public func allows(_ tags: FileTags) -> Bool {
        tags.score >= minScore && (label.map(tags.has) ?? true)
    }
}

extension FolderSource: FileTagStore {
    private func tagFile(_ folder: String) -> URL {
        rootURL.appendingPathComponent(folder).appendingPathComponent(FolderTags.fileName)
    }

    public func readTagFile(in folder: String) async throws -> Data? {
        let url = tagFile(folder)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    public func writeTagFile(_ data: Data, in folder: String, replacing: Bool) async throws {
        try data.write(to: tagFile(folder), options: replacing ? .atomic : .withoutOverwriting)
    }
}

extension DriveVaultSource: FileTagStore {
    public func readTagFile(in folder: String) async throws -> Data? {
        try await VaultSource(bridge: bridge).readTagFile(in: folder)
    }

    public func writeTagFile(_ data: Data, in folder: String, replacing: Bool) async throws {
        try await VaultSource(bridge: bridge).writeTagFile(data, in: folder, replacing: replacing)
    }
}
