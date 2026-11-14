import SwiftUI
import Combine
import CryptoKit
import Foundation

extension Notification.Name {
    public static let openExternalFile = Notification.Name("com.adrianm.imagethat.openExternalFile")
}

public enum ViewMode {
    case grid
    case detail
}

@MainActor
public class AppState: ObservableObject {
    @Published public var mediaSource: (any MediaSource)? {
        // Prefetched media belongs to the old source, and after a lock it is
        // decrypted content that must not outlive the vault.
        didSet { dropPrefetched() }
    }
    @Published public var mediaItems: [MediaItem] = []
    @Published public var selectedIndex: Int = 0
    @Published public var viewMode: ViewMode = .grid
    @Published public var isLoading = false
    @Published public var errorMessage: String?
    @Published public var showVaultUnlock = false

    // Sidebar state
    @Published public var selectedSidebarItem: SidebarItem?
    /// The camera whose panel is showing, if any. A folder selection clears it.
    @Published public var selectedCameraID: String?
    /// Left column; the viewer collapses it and the grid restores it.
    @Published public var sidebarVisibility: NavigationSplitViewVisibility = .all

    private let thumbnailCache = ThumbnailCache()
    private var loadGeneration = 0
    private var currentLoadTask: Task<Void, Never>?

    /// Preloaded full images for instant navigation (next item only, evicted on navigation)
    private var imagePreloadCache: [MediaItem.ID: NSImage] = [:]
    /// The engine prefetch of the next video into the network cache.
    private var videoPrefetch: (id: MediaItem.ID, task: Task<Void, Never>)?
    /// Bumped whenever prefetched media is dropped, so a load that finishes
    /// afterwards is discarded instead of cached.
    private var prefetchGeneration = 0

    // Sources (the Go layer)
    private let bridge = SourceBridge.shared
    /// The sidebar's source sections, rebuilt from `SourceBridge.rows`.
    @Published public private(set) var sidebarGroups: [SidebarGroup] = []
    @Published public var showAddSource = false
    /// When set, the Add Source sheet goes straight to this type's setup.
    @Published public var setupType: SourceTypeView?
    /// The vault `VaultUnlockSheet` is asking about.
    @Published public private(set) var pendingSourceUnlock: SourceUnlockRequest?
    /// The buttons a source offers; empty for every source so far.
    @Published public private(set) var sourceActions: [SourceAction] = []
    /// Subfolders already listed, by the id of the sidebar item they belong to.
    private var sidebarChildren: [UUID: [SidebarItem]] = [:]
    /// Unlocked vaults by vault ID.
    private var openVaults: [String: OpenVault] = [:]
    private var bridgeSubscription: AnyCancellable?
    private var transferErrors: AnyCancellable?
    private var sourcesStartup: Task<Void, Never>?
    /// Finder asked for something, so launch does not open the last location.
    private var openedExternally = false
    /// Bumped by each click or open, so slow work for an older one is dropped.
    private var openGeneration = 0
    /// A selection set here rather than by a click, which must not open again.
    private var selectionMadeInCode: UUID?

    // Favorites
    @Published public var favorites: [SidebarItem] = []
    private static let favoritesKey = "favoritesFolderPaths"

    /// File to select after loading a folder (set by openFile)
    @Published private(set) var pendingSelectionName: String?

    /// Every copy batch, running and finished (the Copies window).
    public let transfers = TransferCenter()

    /// Files being cached for offline use (network sources), keyed by
    /// item URL, with their progress 0...1.
    @Published public private(set) var cacheProgress: [URL: Double] = [:]
    /// Bumped when a file is cached or uncached, so views re-ask the source.
    @Published public private(set) var cacheRevision = 0
    private var cacheTasks: [URL: Task<Void, Never>] = [:]

    public init() {
        bridgeSubscription = bridge.$rows.combineLatest(bridge.$types).sink { [weak self] rows, types in
            self?.rebuildSidebar(rows: rows, types: types)
        }
        transferErrors = transfers.$lastError.compactMap { $0 }.sink { [weak self] message in
            self?.errorMessage = message
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalFileOpen(_:)),
            name: .openExternalFile,
            object: nil
        )
    }

    @objc private func handleExternalFileOpen(_ notification: Notification) {
        guard let url = notification.object as? URL else { return }
        openFile(url: url)
    }

    public func addFavorite(url: URL) {
        guard !favorites.contains(where: { $0.url == url }) else { return }
        favorites.append(SidebarItem(name: url.lastPathComponent, url: url, children: []))
        saveFavorites()
    }

    public func removeFavorite(_ item: SidebarItem) {
        favorites.removeAll { $0.url == item.url }
        saveFavorites()
    }

    private func saveFavorites() {
        AppSettings.shared.set(favorites.map { $0.url.path }, forKey: Self.favoritesKey)
    }

    private func loadFavorites() {
        let paths = AppSettings.shared.stringArray(forKey: Self.favoritesKey) ?? []
        favorites = paths
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { SidebarItem(name: URL(fileURLWithPath: $0).lastPathComponent, url: URL(fileURLWithPath: $0), children: []) }
    }

    /// Called on launch, and again by each window: starts the sources and
    /// the cameras once.
    public func restoreSession() {
        loadFavorites()
        _ = startSources()
        startCameras()
    }

    // MARK: Cameras

    /// Settings key; stored inverted so Bluetooth control is on by default.
    public static let cameraBluetoothOffKey = "cameraBluetoothOff"
    private var camerasStarted = false

    public func selectCamera(_ id: String) {
        selectedSidebarItem = nil
        selectedCameraID = id
    }

    private func startCameras() {
        guard !camerasStarted else { return }
        camerasStarted = true
        do {
            try CameraBridge.shared.start(bluetooth: !AppSettings.shared.bool(forKey: Self.cameraBluetoothOffKey))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public var selectedItem: MediaItem? {
        guard mediaItems.indices.contains(selectedIndex) else { return nil }
        return mediaItems[selectedIndex]
    }

    public var nextItem: MediaItem? {
        guard selectedIndex + 1 < mediaItems.count else { return nil }
        return mediaItems[selectedIndex + 1]
    }

    /// Start loading the item the viewer will most likely show next: a full
    /// image into memory, or the start of a video into the network cache.
    public func prefetch(_ item: MediaItem) {
        switch item.mediaType {
        case .image:
            Task(priority: .background) { await preloadImage(for: item) }
        case .video:
            prefetchVideo(item)
        }
    }

    public func preloadImage(for item: MediaItem) async {
        guard imagePreloadCache[item.id] == nil, item.mediaType == .image,
              let source = mediaSource else { return }
        let generation = prefetchGeneration
        guard let image = try? await source.loadImage(for: item),
              generation == prefetchGeneration else { return }
        // Only the latest prefetch is kept, so skipped images don't pile up.
        imagePreloadCache = [item.id: image]
    }

    public func popPreloadedImage(for item: MediaItem) -> NSImage? {
        imagePreloadCache.removeValue(forKey: item.id)
    }

    /// Has the engine read the video's start and end into the network cache,
    /// so it opens and starts playing from disk. The same for every network
    /// transport; local vaults are already on disk and skip it. Kept on disk,
    /// it also survives going back and forth.
    private func prefetchVideo(_ item: MediaItem) {
        guard videoPrefetch?.id != item.id, let source = mediaSource else { return }
        videoPrefetch?.task.cancel()
        videoPrefetch = (item.id, Task.detached(priority: .utility) {
            await source.prefetch(item)
        })
    }

    private func dropPrefetched() {
        prefetchGeneration += 1
        imagePreloadCache.removeAll()
        videoPrefetch?.task.cancel()
        videoPrefetch = nil
    }

    public var currentItemLabel: String {
        guard !mediaItems.isEmpty else { return "" }
        return "\(selectedIndex + 1) of \(mediaItems.count)"
    }

    // MARK: - Open folder (auto-detects vaults)

    /// ⌘O: choose a folder and add it as a source.
    public func openFolder() {
        guard let url = Self.pickFolder(message: "Choose a folder to browse") else { return }
        openDirectory(url: url)
    }

    /// ⇧⌘O: the same picker. A folder that is a vault asks to unlock it.
    public func openVault() {
        guard let url = Self.pickFolder(message: "Choose an encrypted vault") else { return }
        openDirectory(url: url)
    }

    public static func pickFolder(message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Adds `url` as a `folder` source and opens it; one already saved is
    /// selected instead.
    public func openDirectory(url: URL) {
        openedExternally = true
        Task {
            await startSources().value
            await addFolder(url)
        }
    }

    /// Open a specific file from Finder, loading its parent folder and selecting the file
    public func openFile(url: URL) {
        let parentURL = url.deletingLastPathComponent()
        pendingSelectionName = url.lastPathComponent
        openDirectory(url: parentURL)
    }

    /// A sidebar selection changed.
    public func sidebarSelectionChanged(_ item: SidebarItem) {
        selectedCameraID = nil
        let madeInCode = selectionMadeInCode == item.id
        selectionMadeInCode = nil
        guard !madeInCode else { return }
        if favorites.contains(where: { $0.id == item.id }) {
            openFavorite(url: item.url)
        } else {
            navigateToSidebarItem(item)
        }
    }

    /// Opens a row or subfolder, sending anything locked to the unlock flow so
    /// its ciphertext is never listed.
    public func navigateToSidebarItem(_ item: SidebarItem) {
        guard let sourceID = item.sourceID else { return }
        showVaultUnlock = false
        pendingSourceUnlock = nil
        let vault = openVault(parent: sourceID, root: item.path)
        switch item.route(vaultIsOpen: vault != nil) {
        case .offline:
            retryOffline(item)
        case .unlock:
            let request = SourceUnlockRequest(sourceID: sourceID, root: item.path, name: item.name, localPath: item.localPath)
            openGeneration += 1
            isLoading = true
            let generation = openGeneration
            Task { await submitUnlock(request, password: "", save: false, generation: generation) }
        case .browse:
            if let vault {
                browse(sourceID: vault.id, path: "", name: vault.name)
            } else {
                browse(sourceID: sourceID, path: item.path, name: rootName(of: sourceID) ?? item.name)
            }
        }
    }

    public func unlockVault(password: String, saveToKeychain: Bool = true) {
        guard let request = pendingSourceUnlock else { return }
        pendingSourceUnlock = nil
        openGeneration += 1
        isLoading = true
        let generation = openGeneration
        Task { await submitUnlock(request, password: password, save: saveToKeychain, generation: generation) }
    }

    // MARK: - File operations

    public func moveItem(_ item: MediaItem, to destinationPath: String) {
        guard let source = mediaSource as? WritableMediaSource else { return }
        Task {
            do {
                try await source.moveItem(item, to: destinationPath)
                self.loadMedia(from: mediaSource ?? source)
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func createFolder(named name: String) {
        guard let source = mediaSource as? WritableMediaSource else { return }
        Task {
            do {
                try await source.createDirectory(named: name)
                // Rebuild sidebar to show the new folder
                if let go = source as? GoSource {
                    self.loadSidebarChildren(of: go)
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func deleteItem(_ item: MediaItem) {
        guard let source = mediaSource as? WritableMediaSource else { return }
        Task {
            do {
                try await source.deleteItem(item)
                self.loadMedia(from: mediaSource ?? source)
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Cross-source file transfers

    /// Copies files from Finder into a source, as one Go batch. Go reads them
    /// through its `local` source, so no file is read here.
    public func importFiles(_ urls: [URL], into source: (any MediaSource)?) {
        guard let dest = source as? GoSource, !urls.isEmpty else { return }
        let items = urls.map { url in
            CopyItem(localFile: url, toSource: dest.sourceID, toPath: Self.joined(dest.currentPath, url.lastPathComponent))
        }
        let destination = dest.currentPath.isEmpty ? dest.rootDisplayName : "\(dest.rootDisplayName)/\(dest.currentPath)"
        startCopies(items, destination: destination)
    }

    private func startCopies(_ items: [CopyItem], destination: String) {
        Task {
            do {
                try await transfers.start(items: items, destination: destination) { [weak self] batch in
                    self?.copiesFinished(batch)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Shows what a finished batch brought in. A failure is reported once for
    /// the batch; the Copies window has the details for each file.
    private func copiesFinished(_ batch: TransferBatch) {
        if let mediaSource { loadMedia(from: mediaSource) }
        guard batch.failedCount > 0 else { return }
        if batch.files.count == 1, case .failed(let message) = batch.files[0].state {
            errorMessage = message
        } else {
            errorMessage = "\(batch.failedCount) of \(batch.files.count) files couldn't be copied. Window ▸ Copies shows why."
        }
    }

    /// An item dragged from the browser onto a row or subfolder: within one
    /// source a move, across sources a copy. As before, an item from a vault
    /// goes only into a vault, so nothing decrypted lands on disk. False when
    /// the drop was not taken.
    @discardableResult
    public func handleTransferDrop(_ transfer: MediaTransfer, to sidebarItem: SidebarItem) -> Bool {
        let fromSource = transfer.sourceID, fromPath = transfer.path
        guard let target = dropTarget(sidebarItem),
              openVaults[fromSource] == nil || openVaults[target.id] != nil else { return false }
        let toPath = Self.joined(target.path, (fromPath as NSString).lastPathComponent)
        guard target.id == fromSource else {
            startCopies([CopyItem(fromSource: fromSource, fromPath: fromPath, toSource: target.id, toPath: toPath)],
                        destination: sidebarItem.name)
            return true
        }
        guard toPath != fromPath else { return false }
        Task {
            do {
                try await bridge.rename(sourceID: fromSource, from: fromPath, to: toPath)
                if let mediaSource { loadMedia(from: mediaSource) }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        return true
    }

    private static func joined(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : directory + "/" + name
    }

    // MARK: - Image navigation

    public func navigateNext() {
        guard selectedIndex < mediaItems.count - 1 else { return }
        selectedIndex += 1
    }

    public func navigatePrevious() {
        guard selectedIndex > 0 else { return }
        selectedIndex -= 1
    }

    public func enterDetail(at index: Int) {
        selectedIndex = index
        viewMode = .detail
    }

    public func exitDetail() {
        viewMode = .grid
        dropPrefetched()
    }

    public var isSourceWritable: Bool {
        mediaSource is WritableMediaSource
    }

    public func invalidateThumbnail(for item: MediaItem) {
        // Re-trigger BrowserView's ThumbnailCell task by momentarily replacing the item
        if let index = mediaItems.firstIndex(where: { $0.id == item.id }) {
            mediaItems[index] = item
        }
    }

    public func insertMediaItem(_ item: MediaItem, after existing: MediaItem) {
        if let index = mediaItems.firstIndex(where: { $0.id == existing.id }) {
            mediaItems.insert(item, at: index + 1)
        }
    }

    public func loadThumbnail(for item: MediaItem, size: CGSize) async -> NSImage? {
        // Decoded images for the visible grid (memory only); Go keeps its own
        // preview caches behind the source.
        if let cached = thumbnailCache.get(for: item.id) {
            return cached
        }
        guard let source = mediaSource else { return nil }
        do {
            let thumb = try await source.loadThumbnail(for: item, size: size)
            thumbnailCache.set(thumb, for: item.id)
            return thumb
        } catch {
            return nil
        }
    }

    // MARK: - Private

    private func loadMedia(from source: any MediaSource) {
        // Cancel any in-flight load
        currentLoadTask?.cancel()
        loadGeneration += 1
        let myGeneration = loadGeneration

        errorMessage = nil
        // Don't clear mediaItems immediately — keep showing previous content
        // until new content is ready, to avoid flashing empty state

        // Show loading indicator only if it takes more than 200ms
        let loadingTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled && myGeneration == self.loadGeneration {
                self.isLoading = true
            }
        }

        currentLoadTask = Task {
            do {
                let items = try await source.listMedia()
                loadingTask.cancel()
                // Only apply results if this is still the current load
                guard myGeneration == self.loadGeneration else { return }
                self.mediaItems = items

                // Resolve pending selection if set
                if let name = self.pendingSelectionName,
                   let index = items.firstIndex(where: { $0.name == name }) {
                    self.selectedIndex = index
                    self.viewMode = .detail
                }
                self.pendingSelectionName = nil
                self.isLoading = false
            } catch {
                loadingTask.cancel()
                guard myGeneration == self.loadGeneration else { return }
                self.mediaItems = []
                self.errorMessage = error.localizedDescription
                self.isLoading = false
            }
        }
    }
}

public struct SidebarItem: Identifiable, Hashable {
    public let id: UUID
    public let name: String
    public let url: URL
    public var children: [SidebarItem]
    /// For a subfolder of an unlocked vault: its path within the vault.
    public var vaultPath: String?

    // Items reached through the Go source layer.

    /// The source this row or subfolder belongs to; nil for a favorite.
    public var sourceID: String?
    /// Relative to the source's root.
    public var path = ""
    /// SF Symbol name from the source's type, if it has one.
    public var icon: String?
    public var status = SourceStatus.ready
    public var removable = false
    /// The folder holds a vault, so it opens through unlocking.
    public var isVaultRoot = false
    /// Where it is on this Mac, for folders outside a vault.
    public var localPath: String?

    public init(name: String, url: URL, children: [SidebarItem]) {
        self.id = UUID()
        self.name = name
        self.url = url
        self.children = children
    }

    /// A row for a saved source.
    public init(row: SourceRow) {
        self.init(sourceID: row.sourceID, path: "", name: row.name, localPath: row.path.isEmpty ? nil : row.path)
        icon = row.icon.isEmpty ? nil : row.icon
        status = row.status
        removable = row.removable
    }

    /// A subfolder of a source. `id` follows from the source and path, so the
    /// row keeps its selection and children when the sidebar is rebuilt.
    init(sourceID: String, path: String, name: String, localPath: String?) {
        self.id = Self.stableID(sourceID: sourceID, path: path)
        self.name = name
        self.url = localPath.map { URL(fileURLWithPath: $0) } ?? Self.sourceURL(sourceID: sourceID, path: path)
        self.children = []
        self.sourceID = sourceID
        self.path = path
        self.localPath = localPath
    }

    static func stableID(sourceID: String, path: String) -> UUID {
        let digest = SHA256.hash(data: Data("\(sourceID)/\(path)".utf8))
        return UUID(uuid: Array(digest.prefix(16)).withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
    }

    private static func sourceURL(sourceID: String, path: String) -> URL {
        var parts = URLComponents()
        parts.scheme = "imagethat-source"
        parts.host = sourceID
        parts.path = "/" + path
        return parts.url ?? URL(fileURLWithPath: "/")
    }

    public static func == (lhs: SidebarItem, rhs: SidebarItem) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    /// What clicking this item does. A vault that is not open must not be listed.
    public func route(vaultIsOpen: Bool) -> SourceOpenRoute {
        if status == .offline { return .offline }
        if status == .locked || (isVaultRoot && !vaultIsOpen) { return .unlock }
        return .browse
    }
}

public enum SourceOpenRoute: Equatable {
    case browse, unlock, offline
}

/// One sidebar section of saved sources.
public struct SidebarGroup: Identifiable {
    public let section: String
    public var items: [SidebarItem]

    public var id: String { section }

    /// "googleDrive" reads "Google Drive"; a section is named by its type's Go
    /// code alone, so a new source type needs no Swift.
    public var title: String {
        guard !section.isEmpty else { return "Other" }
        var spaced = ""
        for character in section {
            if character.isUppercase, spaced.last?.isLowercase == true { spaced.append(" ") }
            spaced.append(character)
        }
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }

    /// Sections in the order of their types' `Order`, each only if it has rows.
    /// A row of a type this build does not have goes last, so it can be removed.
    public static func groups(rows: [SourceRow], types: [SourceTypeView]) -> [SidebarGroup] {
        var sections: [String] = []
        for type in types.sorted(by: { $0.order < $1.order }) where !sections.contains(type.section) {
            sections.append(type.section)
        }
        let known = Set(sections)
        return (sections + [""]).compactMap { section in
            let inSection = rows.filter { (known.contains($0.section) ? $0.section : "") == section }
            return inSection.isEmpty ? nil : SidebarGroup(section: section, items: inSection.map(SidebarItem.init(row:)))
        }
    }
}

/// A vault the unlock prompt is open for.
public struct SourceUnlockRequest: Equatable {
    public let sourceID: String
    public let root: String
    public let name: String
    /// Where the vault is on this Mac, when it is on this Mac.
    public let localPath: String?
}

/// What a failed unlock leads to.
public enum UnlockFailureAction: Equatable {
    /// Touch ID was cancelled: nothing to say.
    case stop
    /// The saved password was missing or stale: ask, without an error.
    case prompt
    /// The typed password was wrong: say so and ask again.
    case reportAndPrompt
    case report

    public static func of(_ error: Error, password: String) -> UnlockFailureAction {
        switch (error as? SourceError)?.code {
        case "cancelled": return .stop
        case "wrong_password": return password.isEmpty ? .prompt : .reportAndPrompt
        default: return .report
        }
    }
}

// MARK: - Sources

private struct OpenVault {
    let id: String
    let parent: String
    let root: String
    let name: String
}

extension AppState {
    private static let offlineMessage = "This folder isn't available right now"

    /// Whether the current source is a vault: the "Decrypted in memory only" label.
    public var isVaultOpen: Bool { (mediaSource as? GoSource)?.isVault == true }

    // MARK: Launch

    private func startSources() -> Task<Void, Never> {
        if let sourcesStartup { return sourcesStartup }
        let task = Task { await runSourcesStartup() }
        sourcesStartup = task
        return task
    }

    private func runSourcesStartup() async {
        do {
            try await bridge.managerInit(directory: AppPaths.root.path, host: SourceHostAdapter.make())
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        do {
            let limit = GocryptfsNetworkCache.maxBytes
            try await bridge.configureCache(directory: GocryptfsNetworkCache.directory.path,
                                            budgetBytes: limit > 0 ? limit : .max)
        } catch {
            errorMessage = error.localizedDescription
        }
        await bridge.restore()
        do {
            try await bridge.loadTypes()
            try await bridge.loadRows()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if let folder = CommandLine.arguments.dropFirst().first, !folder.hasPrefix("-") {
            await addFolder(URL(fileURLWithPath: (folder as NSString).expandingTildeInPath))
        } else if !openedExternally {
            await openLastLocation()
        }
    }

    private func openLastLocation() async {
        guard let last = try? await bridge.last(), !last.id.isEmpty,
              let row = bridge.rows.first(where: { $0.sourceID == last.id }), row.status != .offline else { return }
        await open(row: row, at: last.path)
    }

    // MARK: Adding and removing

    /// Connects a source, or finds the one already saved with these values,
    /// and selects and opens it. A cancelled task still adds, but opens nothing.
    public func addSource(typeID: String, values: [String: String]) async throws {
        let id = try await bridge.add(typeID: typeID, values: values)
        let rows = try await bridge.loadRows()
        guard !Task.isCancelled, let row = rows.first(where: { $0.sourceID == id }) else { return }
        select(SidebarItem(row: row))
        open(row: row)
    }

    private func addFolder(_ url: URL) async {
        do {
            try await addSource(typeID: "folder", values: ["path": url.path])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Opens the setup for `type`, or the folder picker when a folder is all it needs.
    public func beginSetup(_ type: SourceTypeView) {
        guard type.canAdd else {
            setupType = nil
            showAddSource = true
            return
        }
        if type.fields.count == 1, let field = type.fields.first, field.kind == .folder {
            showAddSource = false
            setupType = nil
            guard let url = Self.pickFolder(message: "Choose a folder to add") else { return }
            Task {
                do {
                    try await addSource(typeID: type.id, values: [field.id: url.path])
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        } else {
            setupType = type
            showAddSource = true
        }
    }

    /// A menu command: the named type's setup.
    public func beginSetup(typeID: String) {
        if let type = bridge.types.first(where: { $0.id == typeID }) { beginSetup(type) }
    }

    public func row(for item: SidebarItem) -> SourceRow? {
        bridge.rows.first { $0.sourceID == item.sourceID }
    }

    /// Takes the source out of the sidebar. Its files are untouched.
    public func removeSource(row: SourceRow) {
        Task {
            do {
                try await bridge.remove(sourceID: row.sourceID)
            } catch {
                errorMessage = error.localizedDescription
            }
            let rows = (try? await bridge.loadRows()) ?? bridge.rows
            guard !rows.contains(where: { $0.sourceID == row.sourceID }) else { return }

            let closed = openVaults.values.filter { $0.parent == row.sourceID }.map(\.id) + [row.sourceID]
            openVaults = openVaults.filter { $0.value.parent != row.sourceID }
            if selectedSidebarItem?.sourceID.map(closed.contains) == true { selectedSidebarItem = nil }
            if let current = mediaSource as? GoSource, closed.contains(current.sourceID) {
                mediaSource = nil
                mediaItems = []
                sourceActions = []
            }
        }
    }

    // MARK: Opening

    public func open(row: SourceRow) {
        navigateToSidebarItem(SidebarItem(row: row))
    }

    /// A place inside a saved source that is not in the sidebar yet.
    private func open(row: SourceRow, at path: String) async {
        guard !path.isEmpty, ![.locked, .offline].contains(row.status) else {
            select(SidebarItem(row: row))
            open(row: row)
            return
        }
        let name = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent
        // Unknown whether it is a vault: stop, so ciphertext is never listed.
        let siblings: [SourceEntry]
        do {
            siblings = try await bridge.list(sourceID: row.sourceID, path: parent)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        var item = SidebarItem(sourceID: row.sourceID, path: path, name: name, localPath: row.path.isEmpty ? nil : row.path + "/" + path)
        item.isVaultRoot = siblings.first { $0.name == name }?.vaultRoot ?? false
        navigateToSidebarItem(item)
    }

    /// Favorites stay outside the registry. One inside a saved folder opens
    /// there; any other has no source to go through, so it adds one.
    public func openFavorite(url: URL) {
        let path = url.path
        let covering = bridge.rows
            .filter { !$0.path.isEmpty && (path == $0.path || path.hasPrefix($0.path + "/")) }
            .max { $0.path.count < $1.path.count }
        guard let covering else {
            openDirectory(url: url)
            return
        }
        Task { await open(row: covering, at: String(path.dropFirst(covering.path.count + 1))) }
    }

    /// Selects without the click's open, which the caller does itself.
    private func select(_ item: SidebarItem) {
        guard selectedSidebarItem?.id != item.id else { return }
        selectionMadeInCode = item.id
        selectedSidebarItem = item
    }

    /// Go checks again whether the source is there, so one that came back
    /// opens; otherwise the row says why it is dimmed.
    private func retryOffline(_ item: SidebarItem) {
        guard let sourceID = item.sourceID else { return }
        openGeneration += 1
        let generation = openGeneration
        Task {
            var message = Self.offlineMessage
            do {
                _ = try await bridge.list(sourceID: sourceID, path: "")
                if let row = try await bridge.loadRows().first(where: { $0.sourceID == sourceID }), row.status != .offline {
                    guard generation == openGeneration else { return }
                    open(row: row)
                    return
                }
            } catch let error as SourceError where error.code == "auth" {
                message = error.message
            } catch {}
            guard generation == openGeneration else { return }
            selectedSidebarItem = nil
            errorMessage = message
        }
    }

    private func browse(sourceID: String, path: String, name: String) {
        openGeneration += 1
        let generation = openGeneration
        isLoading = true
        sourceActions = []
        Task {
            let source = await GoSource.make(sourceID: sourceID, name: name, currentPath: path, isVault: openVaults[sourceID] != nil)
            guard generation == openGeneration else { return }
            mediaSource = source
            viewMode = .grid
            selectedIndex = 0
            loadMedia(from: source)
            loadSidebarChildren(of: source)
            let vault = openVaults[sourceID]
            try? await bridge.setLast(sourceID: vault?.parent ?? sourceID, path: vault?.root ?? path)
            let actions = (try? await bridge.actions(sourceID: sourceID)) ?? []
            guard generation == openGeneration else { return }
            sourceActions = actions
        }
    }

    /// Files dropped from Finder onto a row or subfolder: imported into it when
    /// it can be written to. A vault that is not open takes nothing.
    public func dropFiles(_ urls: [URL], onto item: SidebarItem) -> Bool {
        guard let target = dropTarget(item) else { return false }
        Task {
            let destination = await GoSource.make(sourceID: target.id, name: target.name, currentPath: target.path,
                                                  isVault: openVaults[target.id] != nil)
            importFiles(urls, into: destination)
        }
        return true
    }

    /// Where a drop onto a row or subfolder goes: an unlocked vault's root,
    /// or the folder itself when it would browse. Nil for a locked, offline or
    /// unopened vault.
    private func dropTarget(_ item: SidebarItem) -> (id: String, path: String, name: String)? {
        guard let sourceID = item.sourceID, item.status != .offline else { return nil }
        if let vault = openVault(parent: sourceID, root: item.path) {
            return (vault.id, "", vault.name)
        }
        guard item.route(vaultIsOpen: false) == .browse else { return nil }
        return (sourceID, item.path, rootName(of: sourceID) ?? item.name)
    }

    public func runAction(_ action: SourceAction) {
        guard let source = mediaSource as? GoSource else { return }
        Task {
            do {
                try await bridge.runAction(sourceID: source.sourceID, action: action.id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Vaults

    private func openVault(parent: String, root: String) -> OpenVault? {
        openVaults.values.first { $0.parent == parent && $0.root == root }
    }

    /// An empty password means the saved one, so a saved password opens
    /// without a prompt.
    private func submitUnlock(_ request: SourceUnlockRequest, password: String, save: Bool, generation: Int) async {
        do {
            let id = try await bridge.unlock(sourceID: request.sourceID, root: request.root, password: password, save: save)
            openVaults[id] = OpenVault(id: id, parent: request.sourceID, root: request.root, name: request.name)
            guard generation == openGeneration else { return }
            browse(sourceID: id, path: "", name: request.name)
        } catch {
            guard generation == openGeneration else { return }
            isLoading = false
            let action = UnlockFailureAction.of(error, password: password)
            if action == .report || action == .reportAndPrompt { errorMessage = error.localizedDescription }
            if action == .prompt || action == .reportAndPrompt {
                pendingSourceUnlock = request
                showVaultUnlock = true
            } else {
                selectedSidebarItem = nil
            }
        }
    }

    /// The unlock prompt's Cancel.
    public func cancelVaultUnlock() {
        showVaultUnlock = false
        pendingSourceUnlock = nil
        selectedSidebarItem = nil
    }

    // MARK: Sidebar tree

    private func rootName(of sourceID: String) -> String? {
        openVaults[sourceID]?.name ?? bridge.rows.first { $0.sourceID == sourceID }?.name
    }

    public func isVaultOpen(_ item: SidebarItem) -> Bool {
        item.sourceID.flatMap { openVault(parent: $0, root: item.path) } != nil
    }

    private func rebuildSidebar(rows: [SourceRow], types: [SourceTypeView]) {
        sidebarGroups = SidebarGroup.groups(rows: rows, types: types).map { group in
            var attached = group
            attached.items = group.items.map(withChildren)
            return attached
        }
    }

    private func withChildren(_ item: SidebarItem) -> SidebarItem {
        var attached = item
        attached.children = (sidebarChildren[item.id] ?? []).map(withChildren)
        return attached
    }

    /// The sidebar item that shows `source`'s current folder: a vault's root
    /// is shown by the row or subfolder it was unlocked from.
    private func sidebarID(sourceID: String, path: String) -> UUID {
        if path.isEmpty, let vault = openVaults[sourceID] {
            return SidebarItem.stableID(sourceID: vault.parent, path: vault.root)
        }
        return SidebarItem.stableID(sourceID: sourceID, path: path)
    }

    private func loadSidebarChildren(of source: GoSource) {
        let parentID = sidebarID(sourceID: source.sourceID, path: source.currentPath)
        let isVault = openVaults[source.sourceID] != nil
        let rootPath = bridge.rows.first { $0.sourceID == source.sourceID }?.path ?? ""
        Task {
            guard let directories = try? await source.listSubdirectories() else { return }
            sidebarChildren[parentID] = directories.map { directory in
                let local = isVault || rootPath.isEmpty ? nil : rootPath + "/" + directory.relativePath
                var child = SidebarItem(sourceID: source.sourceID, path: directory.relativePath, name: directory.name, localPath: local)
                child.vaultPath = isVault ? directory.relativePath : nil
                child.isVaultRoot = directory.isVaultRoot
                return child
            }
            rebuildSidebar(rows: bridge.rows, types: bridge.types)
        }
    }

    /// Deletes a subfolder through its source, leaving for the root if it was open.
    public func deleteSidebarFolder(_ item: SidebarItem) {
        guard let sourceID = item.sourceID else { return }
        let name = rootName(of: sourceID) ?? item.name
        Task {
            do {
                let folder = await GoSource.make(sourceID: sourceID, name: name, currentPath: item.path)
                try await folder.deleteCurrentDirectory()
                let parentPath = (item.path as NSString).deletingLastPathComponent
                if let parent = folder.source(at: parentPath) as? GoSource {
                    loadSidebarChildren(of: parent)
                }
                if selectedSidebarItem?.id == item.id { selectedSidebarItem = nil }
                if let current = mediaSource as? GoSource, current.sourceID == sourceID,
                   current.currentPath == item.path || current.currentPath.hasPrefix(item.path + "/") {
                    browse(sourceID: sourceID, path: "", name: name)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Offline caching

extension AppState {
    public func isCaching(_ item: MediaItem) -> Bool { cacheProgress[item.url] != nil }

    /// Keeps a remote or Drive vault file on this Mac (as ciphertext), so it
    /// opens and plays without the network.
    public func cacheFile(_ item: MediaItem) {
        guard let source = mediaSource as? OfflineCaching, source.canCache, cacheProgress[item.url] == nil else { return }
        let url = item.url
        cacheProgress[url] = 0
        cacheTasks[url] = Task {
            do {
                try await source.cache(item) { done, total in
                    guard total > 0 else { return }
                    Task { @MainActor in
                        if self.cacheProgress[url] != nil { self.cacheProgress[url] = Double(done) / Double(total) }
                    }
                }
            } catch is CancellationError {
            } catch {
                errorMessage = "Couldn't cache \(item.name): \(error.localizedDescription)"
            }
            cacheProgress[url] = nil
            cacheTasks[url] = nil
            cacheRevision += 1
        }
    }

    public func cancelCaching(_ item: MediaItem) {
        cacheTasks[item.url]?.cancel()
    }

    public func uncacheFile(_ item: MediaItem) {
        guard let source = mediaSource as? OfflineCaching else { return }
        Task {
            await source.uncache(item)
            cacheRevision += 1
        }
    }
}