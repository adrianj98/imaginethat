import Foundation
import ImageThatCore

/// Labels gathered from every folder, on a scratch copy of the fixtures.
enum TagIndexTest {
    static func run(plain: URL, vault: URL, check: (String, Bool, String) -> Void) async {
        print("\n--- Label Index Tests ---")
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("imagethat-tags-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        final class Found: @unchecked Sendable { var index = TagIndex() }
        do {
            let photos = dir.appendingPathComponent("photos"), sub = photos.appendingPathComponent("a/b")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.copyItem(at: plain, to: photos)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            try fm.copyItem(at: photos.appendingPathComponent("red.png"), to: sub.appendingPathComponent("red.png"))
            let vaultCopy = dir.appendingPathComponent("vault")
            try fm.copyItem(at: vault, to: vaultCopy)
            let bridge = try GocryptfsBridge(vaultPath: vaultCopy, password: "testpass123")

            let secret = "zebra-secret"
            let top = FolderSource(rootURL: photos), deep = FolderSource(rootURL: sub), locked = VaultSource(bridge: bridge)
            try await top.updateTags(of: "red.png", in: "") { $0.labels = ["Beach"]; $0.score = 4 }
            try await deep.updateTags(of: "red.png", in: "") { $0.labels = ["beach", "Dog"] }
            try await locked.updateTags(of: "test_image.png", in: "") { $0.labels = ["Beach", secret] }

            let vaultPlace = TagPlace(key: vaultCopy.path, name: "vault", bridge: bridge) {
                VaultSource(bridge: bridge, currentPath: $0)
            }
            let found = Found()
            let root = TagPlace.localFolder(photos)
            let exists = await TagScan.run(.local, root: root) { found.index.set($1, in: $0, of: TagPlace.localKey) }
            _ = await TagScan.run(vaultPlace, root: "") { found.index.set($1, in: $0, of: vaultPlace.key) }
            var index = found.index
            check("labels from every folder are counted together",
                  index.labels.first.map { $0.id == "beach" && $0.count == 3 } == true, "\(index.labels)")
            check("scored files are counted", index.scoredCount == 1, "")

            // Saved and read back; a vault's index stays unreadable on disk.
            let store = dir.appendingPathComponent("index")
            try fm.createDirectory(at: store, withIntermediateDirectories: true)
            let folders = index.places[vaultPlace.key] ?? [:]
            try TagIndexStore.save(folders, of: vaultPlace, to: store)
            check("a vault's index is read back", TagIndexStore.load(vaultPlace, from: store) == folders, "")
            let raw = try fm.contentsOfDirectory(at: store, includingPropertiesForKeys: nil).map { try Data(contentsOf: $0) }
            check("a vault's index is encrypted on disk", raw.count == 1 && raw.allSatisfy {
                $0.range(of: Data(secret.utf8)) == nil && $0.range(of: Data("test_image".utf8)) == nil }, "")
            let noKey = TagPlace(key: "other", name: "", bridge: nil, open: vaultPlace.open)
            try TagIndexStore.save(folders, of: noKey, to: store)
            check("without the vault's key nothing is saved", try fm.contentsOfDirectory(atPath: store.path).count == 1, "")

            func results(_ filter: TagFilter) -> TagResultsSource {
                TagResultsSource(filter: filter, folders: index.matches(filter).map {
                    .init(source: ($0.place == TagPlace.localKey ? TagPlace.local : vaultPlace).open($0.folder), files: $0.files)
                })
            }
            let beach = results(TagFilter(label: "BEACH"))
            let items = try await beach.listMedia()
            check("a label lists its files from folders and vaults", items.count == 3, "\(items.map(\.url))")
            for item in items {
                let image = try await beach.loadImage(for: item)
                check("\(item.url) opens through its own folder", image.size.width > 0 && beach.home(of: item) != nil, "")
            }

            // The folder's own file decides, even against an outdated index.
            try await top.updateTags(of: "red.png", in: "") { $0.labels = []; $0.score = 4 }
            check("a label removed in the folder's file drops out",
                  try await results(TagFilter(label: "beach")).listMedia().count == 2, "")
            try fm.removeItem(at: photos.appendingPathComponent("a"))
            let gone = results(TagFilter(label: "Dog"))
            let left = try await gone.listMedia()
            check("a folder that can't be read is reported", left.isEmpty && gone.unreachableFolders == 1, "")

            let again = await TagScan.run(.local, root: root) { found.index.set($1, in: $0, of: TagPlace.localKey) }
            index = found.index
            if let again { index.prune(TagPlace.localKey, under: root, keep: again) }
            check("a scan drops deleted folders",
                  exists != nil && again != nil && index.places[TagPlace.localKey]?.keys.sorted() == [root],
                  "\(index.places[TagPlace.localKey] ?? [:])")
        } catch {
            check("label index", false, error.localizedDescription)
        }
    }
}
