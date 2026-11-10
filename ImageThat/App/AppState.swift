import SwiftUI
import Combine
import CryptoKit
import UniformTypeIdentifiers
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
    @Published public var pendingVaultURL: URL?
    private var pendingVaultRebuildSidebar = false
    /// When auto-routing through a vault root for a deep folder click, this
    /// holds the plain-text path within the vault to land on after unlock.
    private var pendingVaultSubpath: String?

    // Sidebar state
    @Published public var sidebarItems: [SidebarItem] = []
    @Published public var selectedSidebarItem: SidebarItem?
    /// Left column; the viewer collapses it and the grid restores it.
    @Published public var sidebarVisibility: NavigationSplitViewVisibility = .all

    // Google Drive state
    @Published public var googleDriveConnected = false
    @Published public var googleDriveSidebarItems: [SidebarItem] = []
    @Published public var showGoogleDriveSetup = false
    @Published public var isConnectingGoogleDrive = false

    // imagethat-web servers
    @Published public var serverSidebarItems: [SidebarItem] = []
    @Published public var showAddServer = false
    /// Name shown in the unlock prompt when the pending URL is not a path.
    @Published public var pendingVaultDisplayName: String?
    /// Clients keyed by server base URL string, kept for the session.
    private var serverClients: [String: RemoteServerClient] = [:]
    /// Remote vaults this session has unlocked, by RemoteLocation.passwordKey.
    private var unlockedRemoteVaults: Set<String> = []
    private static let serversKey = "imagethatWebServers"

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

    private static let lastFolderKey = "lastOpenedFolderURL"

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
    private var sourcesStartup: Task<Void, Never>?
    /// Finder asked for something, so launch does not open the last location.
    private var openedExternally = false
    /// Bumped by each click or open, so slow work for an older one is dropped.
    private var openGeneration = 0
    /// A selection set here rather than by a click, which must not open again.
    private var selectionMadeInCode: UUID?

    /// Navigation history for going back/up
    @Published public var navigationStack: [URL] = []

    /// Session password cache: vault path → password
    private var vaultPasswords: [String: String] = [:]
    /// Cached master key for the session (after Touch ID)
    private var masterKey: Data?

    /// Vault bridges keyed by vault path — kept alive for the session
    private var vaultBridges: [String: GocryptfsBridge] = [:]
    /// Drive vault sessions keyed by Drive folder ID
    private var driveVaultBridges: [String: GocryptfsBridge] = [:]

    // Favorites
    @Published public var favorites: [SidebarItem] = []
    private static let favoritesKey = "favoritesFolderPaths"

    /// File to select after loading a folder (set by openFile)
    @Published private(set) var pendingSelectionName: String?

    /// Every copy batch, running and finished (the Copies window).
    public let transfers = TransferCenter()

    /// Files being cached for offline use (remote and Drive vaults), keyed by
    /// item URL, with their progress 0...1.
    @Published public private(set) var cacheProgress: [URL: Double] = [:]
    /// Bumped when a file is cached or uncached, so views re-ask the source.
    @Published public private(set) var cacheRevision = 0
    private var cacheTasks: [URL: Task<Void, Never>] = [:]
    /// Per unlocked remote vault (password key): a ciphertext-mode session with
    /// a file cache, which RemoteVaultSource reads cached files through.
    private var remoteCaches: [String: GocryptfsBridge] = [:]

    public init() {
        // The engine does not remember the limit; hand it over before any
        // vault opens.
        GocryptfsNetworkCache.applyLimit()
        bridgeSubscription = bridge.$rows.combineLatest(bridge.$types).sink { [weak self] rows, types in
            self?.rebuildSidebar(rows: rows, types: types)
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

    /// Called on launch, and again by each window: starts the sources once.
    public func restoreSession() {
        loadFavorites()
        _ = startSources()
    }

    /// Load all saved vault passwords on app launch.
    /// - Plaintext mode: reads the JSON file directly, no Touch ID prompt.
    /// - Encrypted mode: fetches the master key from Keychain (triggers Touch ID).
    public func loadSavedPasswords() {
        guard PasswordStore.shared.hasPasswords else { return }

        if PasswordStore.encryptionDisabled {
            // No encryption, no biometric — just read the file.
            if let saved = try? PasswordStore.shared.loadAll() {
                for (path, password) in saved {
                    self.vaultPasswords[path] = password
                }
            }
            return
        }

        guard KeychainManager.shared.hasMasterKey() else { return }
        Task {
            do {
                guard let key = try KeychainManager.shared.getMasterKey() else { return }
                self.masterKey = key
                let saved = try PasswordStore.shared.loadAll(masterKey: key)
                for (path, password) in saved {
                    self.vaultPasswords[path] = password
                }
            } catch {
                // Touch ID cancelled or failed — user can enter passwords manually
            }
        }
    }

    /// Get or create the master key. Creates a new one if none exists.
    private func getOrCreateMasterKey() throws -> Data {
        if let key = masterKey { return key }
        if KeychainManager.shared.hasMasterKey() {
            if let key = try KeychainManager.shared.getMasterKey() {
                masterKey = key
                return key
            }
        }
        // Generate new master key
        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data($0) }
        try KeychainManager.shared.saveMasterKey(keyData)
        masterKey = keyData
        return keyData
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

    /// Lazily load children for a sidebar item if it hasn't been expanded yet.
    private func expandSidebarItem(_ item: SidebarItem) {
        // Already has children — nothing to do
        if !item.children.isEmpty { return }

        let itemID = item.id
        let itemURL = item.url

        if let vaultPath = item.vaultPath {
            // Vault subfolder — load decrypted subfolders
            guard let bridge = vaultBridges[itemURL.path] else { return }
            Task.detached {
                let children = Self.vaultSubfolders(bridge: bridge, path: vaultPath, maxDepth: 1)
                await MainActor.run { [weak self] in
                    self?.updateSidebarChildren(parentID: itemID, children: children)
                }
            }
        } else {
            if isVault(itemURL) {
                // Vault folder — expand with decrypted names if unlocked
                guard let bridge = vaultBridges[itemURL.path] else { return }
                Task.detached {
                    let children = Self.vaultSubfolders(bridge: bridge, path: "", maxDepth: 1)
                    await MainActor.run { [weak self] in
                        self?.updateSidebarChildrenByURL(parentURL: itemURL, children: children)
                    }
                }
            } else {
                // Plain folder — load subfolders
                Task.detached {
                    let children = Self.subfolders(of: itemURL, maxDepth: 1)
                    await MainActor.run { [weak self] in
                        self?.updateSidebarChildren(parentID: itemID, children: children)
                    }
                }
            }
        }
    }

    /// Update a sidebar item's children in the tree by ID.
    private func updateSidebarChildren(parentID: UUID, children: [SidebarItem]) {
        guard !children.isEmpty else { return }
        sidebarItems = sidebarItems.map { updateChildren(in: $0, parentID: parentID, children: children) }
    }

    private func updateChildren(in item: SidebarItem, parentID: UUID, children: [SidebarItem]) -> SidebarItem {
        if item.id == parentID {
            var updated = item
            updated.children = children
            return updated
        }
        var updated = item
        updated.children = item.children.map { updateChildren(in: $0, parentID: parentID, children: children) }
        return updated
    }

    private func tryUnlockVault(url: URL, rebuildSidebar: Bool) {
        // 1. Session cache
        if let password = vaultPasswords[url.path] {
            unlockVault(url: url, password: password, rebuildSidebar: rebuildSidebar)
            return
        }

        // 2. Try to load saved passwords (encrypted mode with Touch ID, or plaintext mode)
        if PasswordStore.shared.hasPasswords {
            Task {
                do {
                    var saved: [String: String] = [:]

                    if PasswordStore.encryptionDisabled {
                        // Plaintext mode — no Touch ID needed
                        saved = try PasswordStore.shared.loadAll(masterKey: nil)
                    } else if KeychainManager.shared.hasMasterKey() {
                        // Encrypted mode — ask for Touch ID
                        guard let key = try KeychainManager.shared.getMasterKey() else {
                            await MainActor.run {
                                self.pendingVaultURL = url
                                self.pendingVaultRebuildSidebar = rebuildSidebar
                                self.showVaultUnlock = true
                            }
                            return
                        }
                        self.masterKey = key
                        saved = try PasswordStore.shared.loadAll(masterKey: key)
                    }

                    // Cache all loaded passwords
                    for (path, password) in saved {
                        self.vaultPasswords[path] = password
                    }

                    // Check if this vault was saved
                    if let password = saved[url.path] {
                        unlockVault(url: url, password: password, rebuildSidebar: rebuildSidebar)
                    } else {
                        await MainActor.run {
                            self.pendingVaultURL = url
                            self.pendingVaultRebuildSidebar = rebuildSidebar
                            self.showVaultUnlock = true
                        }
                    }
                } catch {
                    await MainActor.run {
                        self.pendingVaultURL = url
                        self.pendingVaultRebuildSidebar = rebuildSidebar
                        self.showVaultUnlock = true
                    }
                }
            }
            return
        }

        // 3. No saved passwords — show password prompt
        pendingVaultURL = url
        pendingVaultRebuildSidebar = rebuildSidebar
        showVaultUnlock = true
    }

    public func unlockVault(password: String, saveToKeychain: Bool = true) {
        if let request = pendingSourceUnlock {
            pendingSourceUnlock = nil
            pendingVaultDisplayName = nil
            openGeneration += 1
            isLoading = true
            let generation = openGeneration
            Task { await submitUnlock(request, password: password, save: saveToKeychain, generation: generation) }
            return
        }
        guard let url = pendingVaultURL else { return }
        let rebuild = pendingVaultRebuildSidebar
        let subpath = pendingVaultSubpath
        pendingVaultURL = nil
        pendingVaultRebuildSidebar = false
        pendingVaultSubpath = nil
        pendingVaultDisplayName = nil
        if let remote = RemoteLocation.parse(url), let vaultID = remote.vaultID {
            Task { await self.unlockRemoteVault(server: remote.server, vaultID: vaultID, password: password,
                                                saveToKeychain: saveToKeychain, subpath: subpath) }
            return
        }
        if let remote = RemoteLocation.parse(url), remote.vaultID == nil {
            Task { await self.loginToServer(remote.server, accessPassword: password, save: saveToKeychain) }
            return
        }
        if url.scheme == "gdrive", let folderId = url.host {
            Task { await self.unlockDriveVault(folderId: folderId, password: password, saveToKeychain: saveToKeychain, subpath: subpath) }
            return
        }
        unlockVault(url: url, password: password, rebuildSidebar: rebuild, saveToKeychain: saveToKeychain)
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
                if let vaultSource = source as? VaultSource {
                    self.buildVaultSidebar(bridge: vaultSource.bridge, rootName: vaultSource.bridge.vaultPath.lastPathComponent)
                } else if let folderSource = source as? FolderSource {
                    let rootName = folderSource.rootURL.lastPathComponent
                    let children = Self.subfolders(of: folderSource.rootURL, maxDepth: 1)
                    let rootItem = SidebarItem(name: rootName, url: folderSource.rootURL, children: children)
                    self.sidebarItems = [rootItem]
                } else if let driveVault = source as? DriveVaultSource {
                    self.refreshDriveVaultSidebar(bridge: driveVault.bridge, path: driveVault.currentPath)
                    self.loadMedia(from: driveVault)
                } else if source is GoogleDriveSource {
                    await self.buildGoogleDriveSidebar()
                } else if let remote = source as? RemoteVaultSource {
                    self.refreshRemoteVaultSidebar(remote)
                } else if let go = source as? GoSource {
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

    public func deleteSidebarFolder(_ sidebarItem: SidebarItem) {
        if sidebarItem.sourceID != nil {
            deleteSourceFolder(sidebarItem)
            return
        }
        if sidebarItem.url.scheme == RemoteLocation.scheme {
            deleteRemoteSidebarFolder(sidebarItem)
            return
        }
        guard let vaultPath = sidebarItem.vaultPath,
              let bridge = vaultBridges[sidebarItem.url.path] else { return }

        Task {
            do {
                let source = VaultSource(bridge: bridge, currentPath: vaultPath)
                try await source.deleteCurrentDirectory()
                self.buildVaultSidebar(bridge: bridge, rootName: bridge.vaultPath.lastPathComponent)
                // If we were viewing that folder, go back to root
                if let vaultSource = self.mediaSource as? VaultSource,
                   vaultSource.currentPath == vaultPath {
                    self.openDirectory(url: sidebarItem.url)
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Cross-source file transfers

    /// Import external files (from Finder) into the current media source
    public func importFiles(_ urls: [URL], into source: (any MediaSource)?) {
        guard let dest = source as? WritableMediaSource else {
            print("importFiles: source is not WritableMediaSource")
            return
        }
        print("importFiles: importing \(urls.count) files")

        let jobs = urls.map { url in
            TransferCenter.Job(name: url.lastPathComponent) { reporter in
                let name = url.lastPathComponent
                let destPath = dest.currentPath.isEmpty ? name : "\(dest.currentPath)/\(name)"
                let localSource = FolderSource(rootURL: url.deletingLastPathComponent())
                try await Self.copyFile(from: localSource, item: MediaItem(url: url), engine: .file(url),
                                        to: dest, at: destPath, reporter: reporter)
            }
        }
        let destination = dest.currentPath.isEmpty ? dest.rootDisplayName : "\(dest.rootDisplayName)/\(dest.currentPath)"
        transfers.start(destination: destination, jobs: jobs) { [weak self] batch in
            self?.copiesFinished(batch, fallback: dest)
        }
    }

    /// Shows what a finished batch brought in. A failure is reported once for
    /// the batch; the Copies window has the details for each file.
    private func copiesFinished(_ batch: TransferBatch, fallback: any MediaSource) {
        loadMedia(from: mediaSource ?? fallback)
        guard batch.failedCount > 0 else { return }
        if batch.files.count == 1, case .failed(let message) = batch.files[0].state {
            errorMessage = message
        } else {
            errorMessage = "\(batch.failedCount) of \(batch.files.count) files couldn't be copied. Window ▸ Copies shows why."
        }
    }

    /// Handle a MediaTransfer drop onto a sidebar folder
    /// False when the drop was not taken. Drags between source rows wait for
    /// the Go copy batches.
    @discardableResult
    public func handleTransferDrop(_ transfer: MediaTransfer, to sidebarItem: SidebarItem) -> Bool {
        guard sidebarItem.sourceID == nil else { return false }
        if sidebarItem.url.scheme == RemoteLocation.scheme || RemoteLocation.parse(URL(string: transfer.sourceRootPath) ?? URL(fileURLWithPath: "/")) != nil {
            handleRemoteTransferDrop(transfer, to: sidebarItem)
            return true
        }
        guard let destVaultPath = sidebarItem.vaultPath,
              let destBridge = vaultBridges[sidebarItem.url.path] else { return false }
        let destSource = VaultSource(bridge: destBridge, currentPath: destVaultPath)

        // Same vault → move (preserve existing behaviour)
        if transfer.isVault && transfer.sourceRootPath == sidebarItem.url.path {
            guard let sourceItem = mediaItems.first(where: { $0.url.path == transfer.itemRelativePath }) else { return false }
            moveItem(sourceItem, to: destVaultPath)
            return true
        }

        // Cross-source → copy in the Go engine (retries and resumes on read
        // errors; the file appears only once complete)
        let from: EngineCopySource
        if transfer.isVault, let bridge = vaultBridges[transfer.sourceRootPath] {
            from = .vault(bridge, transfer.itemRelativePath)
        } else {
            let rootURL = URL(fileURLWithPath: transfer.sourceRootPath)
            from = .file(rootURL.appendingPathComponent(transfer.itemRelativePath))
        }
        let destFileName = (transfer.itemRelativePath as NSString).lastPathComponent
        let destPath = destVaultPath.isEmpty ? destFileName : "\(destVaultPath)/\(destFileName)"
        let job = TransferCenter.Job(name: destFileName) { reporter in
            if let size = try? from.size() {
                reporter.report(done: 0, total: size)
                try await Self.checkDestination(destSource, destPath, sourceSize: size)
            }
            try await Self.engineCopy(from, into: destBridge, at: destPath, reporter: reporter)
        }
        transfers.start(destination: sidebarItem.name, jobs: [job]) { [weak self] batch in
            self?.copiesFinished(batch, fallback: destSource)
        }
        return true
    }

    // MARK: - Directory navigation

    public var canGoUp: Bool {
        !navigationStack.isEmpty
    }

    public func goUp() {
        guard let parentURL = navigationStack.popLast() else { return }
        // Don't push to stack again — we're going back
        loadFolderWithoutPush(url: parentURL)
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
        // 1. Decoded images for the visible grid (memory only)
        if let cached = thumbnailCache.get(for: item.id) {
            return cached
        }

        guard let source = mediaSource else { return nil }
        let maxEdge = Int(max(size.width, size.height) * 2) // retina

        // 2. Vault sources: the engine's caches (encrypted memory, disk sealed
        //    with the vault key) and its own decoders for JPEG/PNG/GIF/WebP/BMP.
        let engine = Self.thumbnailer(for: source)
        if let engine,
           let jpeg = try? engine.thumbnail(path: item.url.path, maxEdge: maxEdge),
           let image = NSImage(data: jpeg) {
            thumbnailCache.set(image, for: item.id)
            return image
        }

        // 3. Render here (plain folders, Drive, remote servers; HEIC, RAW and
        //    video for vaults) and hand vault previews back to the engine.
        do {
            let thumb = try await source.loadThumbnail(for: item, size: size)
            thumbnailCache.set(thumb, for: item.id)
            if let engine, let jpeg = thumb.jpegData(compressionFactor: 0.8) {
                try? engine.storeThumbnail(jpeg, path: item.url.path, maxEdge: maxEdge)
            }
            return thumb
        } catch {
            return nil
        }
    }

    /// The engine session behind a vault source, which owns its preview caches.
    private static func thumbnailer(for source: any MediaSource) -> (any VaultThumbnailing)? {
        if let v = source as? VaultSource { return v.bridge }
        if let d = source as? DriveVaultSource { return d.bridge }
        return nil
    }

    /// Point a freshly unlocked session's preview caches at the app's cache
    /// directory. Entries are sealed with the vault's own key, so the directory
    /// is shared by every vault and unreadable without each one's password.
    private func configureThumbnails(_ bridge: any VaultThumbnailing, sourceID: String) {
        do {
            try bridge.configureThumbnails(sourceID: sourceID, diskDir: AppPaths.thumbnailCache, memBytes: 0, diskBytes: 0)
        } catch {
            print("thumbnail cache unavailable for \(sourceID): \(error)")
        }
    }

    // MARK: - Private

    private func isVault(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent("gocryptfs.conf").path)
    }

    private func loadFolderWithoutPush(url: URL) {
        loadFolder(url: url, rebuildSidebar: true)
    }

    private func loadFolder(url: URL, rebuildSidebar: Bool) {
        AppSettings.shared.setURL(url, forKey: Self.lastFolderKey)
        let source = FolderSource(rootURL: url)
        self.mediaSource = source
        self.viewMode = .grid
        self.selectedIndex = 0
        loadMedia(from: source)

        if rebuildSidebar {
            let rootName = url.lastPathComponent
            Task.detached {
                let children = Self.subfolders(of: url, maxDepth: 1)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    let rootItem = SidebarItem(name: rootName, url: url, children: children)
                    self.sidebarItems = [rootItem]
                }
            }
        }
    }

    private func unlockVault(url: URL, password: String, rebuildSidebar: Bool = true, saveToKeychain: Bool = true) {
        isLoading = true
        Task {
            do {
                let bridge = try GocryptfsBridge(vaultPath: url, password: password)
                configureThumbnails(bridge, sourceID: url.path)
                vaultPasswords[url.path] = password
                // Save password to file if user opted in
                if saveToKeychain {
                    if PasswordStore.encryptionDisabled {
                        // Plaintext mode — save without Touch ID
                        try? PasswordStore.shared.save(password: password, forVault: url.path, masterKey: nil)
                    } else {
                        // Encrypted mode — get or create master key
                        if let key = try? getOrCreateMasterKey() {
                            try? PasswordStore.shared.save(password: password, forVault: url.path, masterKey: key)
                        }
                    }
                }
                vaultBridges[url.path] = bridge
                let source = VaultSource(bridge: bridge)
                self.mediaSource = source
                self.viewMode = .grid
                self.selectedIndex = 0
                if rebuildSidebar {
                    buildVaultSidebar(bridge: bridge, rootName: url.lastPathComponent)
                } else {
                    // Expand the vault's children in the existing sidebar
                    expandVaultInSidebar(bridge: bridge, vaultURL: url)
                }
                loadMedia(from: source)
            } catch {
                self.errorMessage = error.localizedDescription
                self.isLoading = false
            }
        }
    }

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

    /// After unlocking a vault via sidebar click, expand its children in the sidebar tree.
    private func expandVaultInSidebar(bridge: GocryptfsBridge, vaultURL: URL) {
        Task.detached {
            let children = Self.vaultSubfolders(bridge: bridge, path: "", maxDepth: 1)
            await MainActor.run { [weak self] in
                self?.updateSidebarChildrenByURL(parentURL: vaultURL, children: children)
            }
        }
    }

    private func updateSidebarChildrenByURL(parentURL: URL, children: [SidebarItem]) {
        guard !children.isEmpty else { return }
        sidebarItems = sidebarItems.map { updateChildrenByURL(in: $0, parentURL: parentURL, children: children) }
    }

    private func updateChildrenByURL(in item: SidebarItem, parentURL: URL, children: [SidebarItem]) -> SidebarItem {
        if item.url == parentURL && item.vaultPath == nil {
            var updated = item
            updated.children = children
            return updated
        }
        var updated = item
        updated.children = item.children.map { updateChildrenByURL(in: $0, parentURL: parentURL, children: children) }
        return updated
    }

    // MARK: - Sidebar building (off main thread, depth-limited)

    nonisolated private static func subfolders(of url: URL, maxDepth: Int) -> [SidebarItem] {
        guard maxDepth > 0 else { return [] }
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        return contents
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            .map { subURL in
                // Don't recurse into vault directories — their contents are encrypted
                let isVault = fm.fileExists(atPath: subURL.appendingPathComponent("gocryptfs.conf").path)
                let children = isVault ? [] : subfolders(of: subURL, maxDepth: maxDepth - 1)
                return SidebarItem(name: subURL.lastPathComponent, url: subURL, children: children)
            }
    }

    private func buildVaultSidebar(bridge: GocryptfsBridge, rootName: String) {
        let vaultURL = bridge.vaultPath
        Task.detached { [weak self] in
            let children = Self.vaultSubfolders(bridge: bridge, path: "", maxDepth: 3)
            let rootItem = SidebarItem(name: rootName, url: vaultURL, vaultPath: "", children: children)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.sidebarItems = [rootItem]
                self.selectedSidebarItem = rootItem
            }
        }
    }

    nonisolated private static func vaultSubfolders(bridge: GocryptfsBridge, path: String, maxDepth: Int) -> [SidebarItem] {
        guard maxDepth > 0 else { return [] }
        let vaultSource = VaultSource(bridge: bridge, currentPath: path)
        guard let subdirs = try? vaultSource.listSubdirectories(path: path) else { return [] }
        return subdirs.map { dir in
            SidebarItem(
                name: dir.name,
                url: bridge.vaultPath,
                vaultPath: dir.path,
                children: vaultSubfolders(bridge: bridge, path: dir.path, maxDepth: maxDepth - 1)
            )
        }
    }

    // MARK: - Google Drive

    private func restoreGoogleDriveSession() {
        // Use Task.detached so the restore doesn't sit behind a busy MainActor
        // (e.g. while the sidebar/detail are still building). With a plain
        // `Task { ... }` the inherited @MainActor isolation made restore stall
        // for many seconds at app launch, leaving the Drive section stuck on
        // "Connect Google Drive" even when a refresh token was saved.
        Task.detached { [weak self] in
            GoogleDriveService.shared.loadSavedCredentials()
            guard GoogleDriveService.shared.isConnected else { return }
            guard let self else { return }
            await MainActor.run { self.googleDriveConnected = true }
            await self.buildGoogleDriveSidebar()
        }
    }

    public func connectGoogleDrive(clientId: String, clientSecret: String) {
        isConnectingGoogleDrive = true
        Task {
            do {
                try await GoogleDriveService.shared.authorize(clientId: clientId, clientSecret: clientSecret)
                googleDriveConnected = true
                showGoogleDriveSetup = false
                await buildGoogleDriveSidebar()
            } catch GoogleDriveError.authCancelled {
                // User-initiated cancel — silent, no error banner.
            } catch {
                errorMessage = error.localizedDescription
            }
            isConnectingGoogleDrive = false
        }
    }

    public func cancelConnectGoogleDrive() {
        GoogleDriveService.shared.cancelAuthorization()
    }

    public func disconnectGoogleDrive() {
        GoogleDriveService.shared.disconnect()
        googleDriveConnected = false
        googleDriveSidebarItems = []
        if mediaSource is GoogleDriveSource {
            mediaSource = nil
            mediaItems = []
        }
    }

    func navigateToGoogleDriveFolder(folderId: String) {
        // Already unlocked: browse it, don't derive the key again.
        if driveVaultBridges[folderId] != nil {
            navigateToDriveVaultFolder(rootFolderId: folderId, path: "")
            return
        }
        Task {
            // A vault itself, or a folder INSIDE one: unlock the vault root and
            // land directly at the sub-path the user clicked (so they see
            // *their* photos, not the vault root).
            if let match = await GoogleDriveService.shared.findVaultRoot(forDescendant: folderId) {
                let subpath = match.descendantPath.joined(separator: "/")
                self.tryUnlockDriveVault(folderId: match.rootFolderId, navigateToSubpath: subpath.isEmpty ? nil : subpath)
                return
            }
            let source = GoogleDriveSource(folderId: folderId)
            self.mediaSource = source
            self.viewMode = .grid
            self.selectedIndex = 0
            self.loadMedia(from: source)
        }
    }

    private func buildGoogleDriveSidebar() async {
        do {
            let folders = try await GoogleDriveService.shared.listFolders(in: "root")
            let children = folders.map { folder in
                SidebarItem(name: folder.name, url: URL(string: "gdrive://\(folder.id)")!, children: [])
            }
            let root = SidebarItem(name: "My Drive", url: URL(string: "gdrive://root")!, children: children)
            googleDriveSidebarItems = [root]
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func expandGoogleDriveSidebarItem(_ item: SidebarItem) {
        guard item.children.isEmpty, let folderId = item.url.host else { return }
        let itemID = item.id
        // Inside a Drive vault the Drive folder names are gocryptfs ciphertext:
        // list the decrypted tree from the unlocked vault instead.
        if let bridge = driveVaultBridges[folderId] {
            loadDriveVaultSidebarChildren(bridge: bridge, path: item.vaultPath ?? "", parentID: itemID)
            return
        }
        if item.vaultPath != nil { return } // locked vault subfolder: nothing to show yet
        Task {
            do {
                let entries = try await GoogleDriveService.shared.list(in: folderId, mediaOnly: false)
                // A locked vault shows no children; they appear decrypted once
                // it is unlocked (see unlockDriveVault).
                if entries.contains(where: { !$0.isFolder && $0.name == "gocryptfs.conf" }) {
                    return
                }
                let folders = entries
                    .filter(\.isFolder)
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                let children = folders.map { folder in
                    SidebarItem(name: folder.name, url: URL(string: "gdrive://\(folder.id)")!, children: [])
                }
                updateGoogleDriveSidebarChildren(parentID: itemID, children: children)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func updateGoogleDriveSidebarChildren(parentID: UUID, children: [SidebarItem]) {
        func update(_ items: [SidebarItem]) -> [SidebarItem] {
            items.map { item in
                guard item.id == parentID else {
                    var copy = item
                    copy.children = update(item.children)
                    return copy
                }
                var copy = item
                copy.children = children
                return copy
            }
        }
        googleDriveSidebarItems = update(googleDriveSidebarItems)
    }

    /// Decrypted subfolders of `path` in an unlocked Drive vault, as sidebar
    /// items that keep the vault root's Drive ID in their URL and the
    /// plaintext vault path in `vaultPath`, like local vault items.
    private func loadDriveVaultSidebarChildren(bridge: GocryptfsBridge, path: String, parentID: UUID) {
        let rootId = bridge.driveFolderId
        Task.detached {
            // listDirectory blocks on Drive requests; keep it off the main actor.
            let entries = (try? bridge.listDirectory(path: path)) ?? []
            let children = entries
                .filter { $0.isDirectory && !$0.name.hasPrefix(".") }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                .map { entry in
                    SidebarItem(name: entry.name, url: URL(string: "gdrive://\(rootId)")!,
                                vaultPath: path.isEmpty ? entry.name : "\(path)/\(entry.name)", children: [])
                }
            await MainActor.run { [weak self] in
                self?.updateGoogleDriveSidebarChildren(parentID: parentID, children: children)
            }
        }
    }

    /// Re-list the decrypted children of the sidebar item for `path` in the
    /// Drive vault rooted at `rootId` (after a folder is created or deleted).
    private func refreshDriveVaultSidebar(bridge: GocryptfsBridge, path: String) {
        let rootURL = URL(string: "gdrive://\(bridge.driveFolderId)")!
        let target = findItem(in: googleDriveSidebarItems) { item in
            item.url == rootURL && (item.vaultPath ?? "") == path
        }
        if let target { loadDriveVaultSidebarChildren(bridge: bridge, path: path, parentID: target.id) }
    }

    private func navigateToDriveVaultFolder(rootFolderId: String, path: String) {
        guard let bridge = driveVaultBridges[rootFolderId] else {
            tryUnlockDriveVault(folderId: rootFolderId, navigateToSubpath: path)
            return
        }
        if let current = mediaSource as? DriveVaultSource, current.bridge === bridge, current.currentPath == path { return }
        let source = DriveVaultSource(bridge: bridge, currentPath: path)
        mediaSource = source
        viewMode = .grid
        selectedIndex = 0
        loadMedia(from: source)
    }

    /// Delete a folder inside an unlocked Drive vault from the sidebar.
    public func deleteDriveVaultSidebarFolder(_ item: SidebarItem) {
        guard let rootId = item.url.host, let path = item.vaultPath, !path.isEmpty,
              let bridge = driveVaultBridges[rootId] else { return }
        Task {
            do {
                try await DriveVaultSource(bridge: bridge, currentPath: path).deleteCurrentDirectory()
                let parent = (path as NSString).deletingLastPathComponent
                self.refreshDriveVaultSidebar(bridge: bridge, path: parent == "." ? "" : parent)
                if let current = self.mediaSource as? DriveVaultSource, current.bridge === bridge,
                   current.currentPath == path || current.currentPath.hasPrefix(path + "/") {
                    self.navigateToDriveVaultFolder(rootFolderId: rootId, path: "")
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Maps a path of Drive folder names inside a vault (gocryptfs ciphertext,
    /// as `findVaultRoot` reports them) to the plaintext vault path.
    nonisolated private static func plainVaultPath(cipherComponents: [String], bridge: GocryptfsBridge) -> String? {
        var plain = ""
        for component in cipherComponents {
            guard let entries = try? bridge.listDirectory(path: plain) else { return nil }
            let match = entries.first { entry in
                guard entry.isDirectory else { return false }
                let candidate = plain.isEmpty ? entry.name : "\(plain)/\(entry.name)"
                return bridge.cipherPath(forPlainPath: candidate, isDir: true)
                    .map { ($0 as NSString).lastPathComponent == component } ?? false
            }
            guard let match else { return nil }
            plain = plain.isEmpty ? match.name : "\(plain)/\(match.name)"
        }
        return plain
    }

    public func deleteGoogleDriveSidebarFolder(_ item: SidebarItem) {
        guard let folderId = item.url.host else { return }
        Task {
            do {
                try await GoogleDriveService.shared.deleteFile(fileId: folderId)
                await buildGoogleDriveSidebar()
                if let driveSource = mediaSource as? GoogleDriveSource, driveSource.folderId == folderId {
                    navigateToGoogleDriveFolder(folderId: "root")
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Drive Vault unlock

    private func tryUnlockDriveVault(folderId: String, navigateToSubpath: String? = nil) {
        let cacheKey = "gdrive://\(folderId)"
        self.pendingVaultSubpath = navigateToSubpath

        // 1. Session cache
        if let password = vaultPasswords[cacheKey] {
            Task { await self.unlockDriveVault(folderId: folderId, password: password, saveToKeychain: false, subpath: navigateToSubpath) }
            return
        }

        // 2. Try saved passwords
        if PasswordStore.shared.hasPasswords {
            Task {
                do {
                    var saved: [String: String] = [:]
                    if PasswordStore.encryptionDisabled {
                        saved = try PasswordStore.shared.loadAll(masterKey: nil)
                    } else if KeychainManager.shared.hasMasterKey() {
                        guard let key = try KeychainManager.shared.getMasterKey() else {
                            await MainActor.run {
                                self.pendingVaultURL = URL(string: cacheKey)!
                                self.showVaultUnlock = true
                            }
                            return
                        }
                        self.masterKey = key
                        saved = try PasswordStore.shared.loadAll(masterKey: key)
                    }
                    for (path, password) in saved { self.vaultPasswords[path] = password }
                    if let password = saved[cacheKey] {
                        await self.unlockDriveVault(folderId: folderId, password: password, saveToKeychain: false, subpath: navigateToSubpath)
                    } else {
                        await MainActor.run {
                            self.pendingVaultURL = URL(string: cacheKey)!
                            self.showVaultUnlock = true
                        }
                    }
                } catch {
                    await MainActor.run {
                        self.pendingVaultURL = URL(string: cacheKey)!
                        self.showVaultUnlock = true
                    }
                }
            }
            return
        }

        // 3. No saved passwords — show prompt
        pendingVaultURL = URL(string: cacheKey)!
        showVaultUnlock = true
    }

    private func unlockDriveVault(folderId: String, password: String, saveToKeychain: Bool = true, subpath: String? = nil) async {
        isLoading = true
        do {
            let bridge = try await GoogleDriveService.shared.openVault(folderId: folderId, password: password)
            let cacheKey = "gdrive://\(folderId)"
            configureThumbnails(bridge, sourceID: cacheKey)
            vaultPasswords[cacheKey] = password
            if saveToKeychain {
                if PasswordStore.encryptionDisabled {
                    try? PasswordStore.shared.save(password: password, forVault: cacheKey, masterKey: nil)
                } else if let key = try? getOrCreateMasterKey() {
                    try? PasswordStore.shared.save(password: password, forVault: cacheKey, masterKey: key)
                }
            }
            driveVaultBridges[folderId] = bridge

            // A subpath from findVaultRoot is made of Drive folder names, which
            // inside a vault are ciphertext; map it to the plaintext path.
            var path = subpath ?? ""
            if !path.isEmpty {
                let given = path
                let resolved = await Task.detached { () -> String? in
                    if (try? bridge.listDirectory(path: given)) != nil { return given }
                    return Self.plainVaultPath(cipherComponents: given.split(separator: "/").map(String.init), bridge: bridge)
                }.value
                path = resolved ?? ""
            }

            // Show the vault's folders decrypted under its sidebar item.
            let rootURL = URL(string: cacheKey)!
            if let rootItem = findItem(in: googleDriveSidebarItems, where: { $0.url == rootURL && $0.vaultPath == nil }) {
                loadDriveVaultSidebarChildren(bridge: bridge, path: "", parentID: rootItem.id)
            }

            let source = DriveVaultSource(bridge: bridge, currentPath: path)
            self.mediaSource = source
            self.viewMode = .grid
            self.selectedIndex = 0
            loadMedia(from: source)
        } catch {
            self.errorMessage = error.localizedDescription
            self.isLoading = false
        }
    }
}

public struct SidebarItem: Identifiable, Hashable {
    public let id: UUID
    public let name: String
    public let url: URL
    public var children: [SidebarItem]
    /// For vault items: the relative path within the vault. nil for plain folders.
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
        self.vaultPath = nil
    }

    public init(name: String, url: URL, vaultPath: String, children: [SidebarItem]) {
        self.id = UUID()
        self.name = name
        self.url = url
        self.children = children
        self.vaultPath = vaultPath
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
        guard let sourceID = item.sourceID, item.status != .offline else { return false }
        let target: (id: String, path: String, name: String)
        if let vault = openVault(parent: sourceID, root: item.path) {
            target = (vault.id, "", vault.name)
        } else if item.route(vaultIsOpen: false) == .browse {
            target = (sourceID, item.path, rootName(of: sourceID) ?? item.name)
        } else {
            return false
        }
        Task {
            let destination = await GoSource.make(sourceID: target.id, name: target.name, currentPath: target.path,
                                                  isVault: openVaults[target.id] != nil)
            importFiles(urls, into: destination)
        }
        return true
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
                pendingVaultDisplayName = request.name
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
        pendingVaultURL = nil
        pendingVaultDisplayName = nil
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
    private func deleteSourceFolder(_ item: SidebarItem) {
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

// MARK: - imagethat-web servers

extension AppState {
    /// Display names of remote vaults, by RemoteLocation.passwordKey.
    private static var remoteVaultNames: [String: String] = [:]

    private func restoreServers() {
        for server in AppSettings.shared.stringArray(forKey: Self.serversKey) ?? [] {
            if let base = URL(string: server) { serverClients[server] = RemoteServerClient(baseURL: base) }
        }
        Task { await buildServerSidebar() }
    }

    /// Checks the server answers, then remembers it and lists its vaults.
    ///
    /// A client-decrypt server needs its access password first: without one
    /// this throws RemoteServerError.accessPasswordRequired so the sheet can
    /// ask for it. A good access password is remembered like a vault password.
    public func addServer(_ input: String, accessPassword: String? = nil,
                          saveAccessPassword: Bool = true) async throws {
        guard let server = Self.normalizeServerURL(input), let base = URL(string: server) else {
            throw RemoteServerError.invalidServerURL
        }
        let client = serverClients[server] ?? RemoteServerClient(baseURL: base)
        if try await client.serverMode() == .clientDecrypt, !client.hasAccessPassword {
            guard let accessPassword, !accessPassword.isEmpty else { throw RemoteServerError.accessPasswordRequired }
            try await client.login(accessPassword: accessPassword)
            rememberAccessPassword(accessPassword, server: server, save: saveAccessPassword)
        }
        _ = try await client.listVaults()
        serverClients[server] = client
        var saved = AppSettings.shared.stringArray(forKey: Self.serversKey) ?? []
        if !saved.contains(server) {
            saved.append(server)
            AppSettings.shared.set(saved, forKey: Self.serversKey)
        }
        await buildServerSidebar()
    }

    public func removeServer(_ item: SidebarItem) {
        guard let server = RemoteLocation.parse(item.url)?.server else { return }
        let client = serverClients.removeValue(forKey: server)
        // Logging out locks every vault this app unlocked on that server.
        Task { try? await client?.logout() }
        unlockedRemoteVaults = unlockedRemoteVaults.filter {
            URL(string: $0).flatMap(RemoteLocation.parse)?.server != server
        }
        remoteCaches = remoteCaches.filter {
            URL(string: $0.key).flatMap(RemoteLocation.parse)?.server != server
        }
        let saved = (AppSettings.shared.stringArray(forKey: Self.serversKey) ?? []).filter { $0 != server }
        AppSettings.shared.set(saved, forKey: Self.serversKey)
        serverSidebarItems.removeAll { RemoteLocation.parse($0.url)?.server == server }
        if let remote = mediaSource as? RemoteVaultSource, remote.client === client {
            mediaSource = nil
            mediaItems = []
        }
    }

    /// Accepts "nas.local:8347" as well as full URLs. Loopback defaults to
    /// http, anything else to https: the server refuses plain HTTP off loopback.
    public nonisolated static func normalizeServerURL(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            let host = text.split(separator: ":").first.map(String.init) ?? text
            let loopback = host == "localhost" || host.hasPrefix("127.") || text.hasPrefix("[::1]")
            text = (loopback ? "http://" : "https://") + text
        }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), let scheme = url.scheme, ["http", "https"].contains(scheme),
              url.host != nil else { return nil }
        return url.absoluteString
    }

    private static func serverDisplayName(_ server: String) -> String {
        guard let url = URL(string: server), let host = url.host else { return server }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    private func buildServerSidebar() async {
        var items: [SidebarItem] = []
        for server in AppSettings.shared.stringArray(forKey: Self.serversKey) ?? [] {
            guard let client = serverClients[server] else { continue }
            // A client-decrypt server lists vaults only after login; use an
            // access password this session already holds, without prompting.
            if !client.hasAccessPassword, let access = vaultPasswords[Self.accessPasswordKey(server)],
               (try? await client.serverMode()) == .clientDecrypt {
                try? await client.login(accessPassword: access)
            }
            // An unreachable server still gets a row, so it can be removed.
            let vaults = (try? await client.listVaults()) ?? []
            let children = vaults.map { vault -> SidebarItem in
                Self.remoteVaultNames[RemoteLocation.passwordKey(server: server, vaultID: vault.id)] = vault.name
                return SidebarItem(name: vault.name, url: RemoteLocation.url(server: server, vaultID: vault.id),
                                   vaultPath: "", children: [])
            }
            items.append(SidebarItem(name: Self.serverDisplayName(server), url: RemoteLocation.url(server: server),
                                     children: children))
        }
        serverSidebarItems = items
    }

    private func navigateToRemoteSidebarItem(_ item: SidebarItem) {
        guard let location = RemoteLocation.parse(item.url) else { return }
        guard let vaultID = location.vaultID else {
            // A server row with no vaults may have been offline, or be a
            // client-decrypt server this session has not logged in to yet.
            if item.children.isEmpty { Task { await loginToServerIfNeeded(location.server) } }
            return
        }
        let path = item.vaultPath ?? ""
        let key = RemoteLocation.passwordKey(server: location.server, vaultID: vaultID)
        guard unlockedRemoteVaults.contains(key), let client = serverClients[location.server] else {
            tryUnlockRemoteVault(server: location.server, vaultID: vaultID, subpath: path)
            return
        }
        expandRemoteSidebarItem(item, client: client, vaultID: vaultID)
        if let current = mediaSource as? RemoteVaultSource, current.client === client,
           current.vaultID == vaultID, current.currentPath == path { return }
        showRemoteVault(client: client, vaultID: vaultID, key: key, path: path)
    }

    private func showRemoteVault(client: RemoteServerClient, vaultID: String, key: String, path: String) {
        let source = RemoteVaultSource(client: client, vaultID: vaultID,
                                       vaultName: Self.remoteVaultNames[key] ?? "Vault", currentPath: path,
                                       cache: remoteCaches[key])
        mediaSource = source
        viewMode = .grid
        selectedIndex = 0
        loadMedia(from: source)
    }

    private func tryUnlockRemoteVault(server: String, vaultID: String, subpath: String) {
        let key = RemoteLocation.passwordKey(server: server, vaultID: vaultID)

        // 1. Session cache
        if let password = vaultPasswords[key] {
            Task { await unlockRemoteVault(server: server, vaultID: vaultID, password: password,
                                           saveToKeychain: false, subpath: subpath) }
            return
        }

        // 2. Saved passwords, else 3. prompt
        Task {
            if PasswordStore.shared.hasPasswords, let password = await savedPassword(forKey: key) {
                await unlockRemoteVault(server: server, vaultID: vaultID, password: password,
                                        saveToKeychain: false, subpath: subpath)
            } else {
                promptForRemoteVault(key: key, subpath: subpath)
            }
        }
    }

    private func promptForRemoteVault(key: String, subpath: String) {
        pendingVaultURL = URL(string: key)
        pendingVaultSubpath = subpath
        pendingVaultDisplayName = Self.remoteVaultNames[key]
        showVaultUnlock = true
    }

    /// Loads remembered passwords (Touch ID in encrypted mode) and returns the one for `key`.
    private func savedPassword(forKey key: String) async -> String? {
        do {
            var saved: [String: String] = [:]
            if PasswordStore.encryptionDisabled {
                saved = try PasswordStore.shared.loadAll(masterKey: nil)
            } else if KeychainManager.shared.hasMasterKey() {
                guard let masterKey = try KeychainManager.shared.getMasterKey() else { return nil }
                self.masterKey = masterKey
                saved = try PasswordStore.shared.loadAll(masterKey: masterKey)
            }
            for (path, password) in saved { vaultPasswords[path] = password }
            return saved[key]
        } catch {
            return nil
        }
    }

    private func unlockRemoteVault(server: String, vaultID: String, password: String,
                                   saveToKeychain: Bool, subpath: String?) async {
        guard let client = serverClients[server] else { return }
        let key = RemoteLocation.passwordKey(server: server, vaultID: vaultID)
        isLoading = true
        do {
            try await client.unlock(vaultID: vaultID, password: password)
            vaultPasswords[key] = password
            if saveToKeychain {
                if PasswordStore.encryptionDisabled {
                    try? PasswordStore.shared.save(password: password, forVault: key, masterKey: nil)
                } else if let masterKey = try? getOrCreateMasterKey() {
                    try? PasswordStore.shared.save(password: password, forVault: key, masterKey: masterKey)
                }
            }
            unlockedRemoteVaults.insert(key)
            openRemoteCache(server: server, vaultID: vaultID, password: password, key: key)
            showRemoteVault(client: client, vaultID: vaultID, key: key, path: subpath ?? "")
            if let root = findItem(in: serverSidebarItems, where: { $0.url.absoluteString == key && $0.vaultPath == "" }) {
                expandRemoteSidebarItem(root, client: client, vaultID: vaultID)
            }
        } catch RemoteServerError.wrongPassword {
            // A remembered password may be stale; ask again.
            vaultPasswords[key] = nil
            isLoading = false
            errorMessage = RemoteServerError.wrongPassword.localizedDescription
            promptForRemoteVault(key: key, subpath: subpath ?? "")
        } catch RemoteServerError.accessPasswordRequired, RemoteServerError.wrongAccessPassword {
            // A client-decrypt server this session has not logged in to.
            isLoading = false
            vaultPasswords[key] = password
            await loginToServerIfNeeded(server)
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    /// Key a server's access password is remembered under, beside vault
    /// passwords; the server URL without a vault cannot collide with them.
    private static func accessPasswordKey(_ server: String) -> String {
        RemoteLocation.url(server: server).absoluteString
    }

    private func rememberAccessPassword(_ password: String, server: String, save: Bool) {
        let key = Self.accessPasswordKey(server)
        vaultPasswords[key] = password
        guard save else { return }
        if PasswordStore.encryptionDisabled {
            try? PasswordStore.shared.save(password: password, forVault: key, masterKey: nil)
        } else if let masterKey = try? getOrCreateMasterKey() {
            try? PasswordStore.shared.save(password: password, forVault: key, masterKey: masterKey)
        }
    }

    /// For a client-decrypt server not yet logged in to: logs in with the
    /// session's or a saved access password, else asks for it.
    private func loginToServerIfNeeded(_ server: String) async {
        guard let client = serverClients[server] else { return }
        guard (try? await client.serverMode()) == .clientDecrypt, !client.hasAccessPassword else {
            await buildServerSidebar()
            return
        }
        let key = Self.accessPasswordKey(server)
        var password = vaultPasswords[key]
        if password == nil, PasswordStore.shared.hasPasswords {
            password = await savedPassword(forKey: key)
        }
        if let password {
            await loginToServer(server, accessPassword: password, save: false)
        } else {
            promptForServerLogin(server)
        }
    }

    private func loginToServer(_ server: String, accessPassword: String, save: Bool) async {
        guard let client = serverClients[server] else { return }
        do {
            try await client.login(accessPassword: accessPassword)
            rememberAccessPassword(accessPassword, server: server, save: save)
            await buildServerSidebar()
        } catch RemoteServerError.wrongAccessPassword {
            vaultPasswords[Self.accessPasswordKey(server)] = nil
            errorMessage = RemoteServerError.wrongAccessPassword.localizedDescription
            promptForServerLogin(server)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func promptForServerLogin(_ server: String) {
        pendingVaultURL = RemoteLocation.url(server: server)
        pendingVaultSubpath = nil
        pendingVaultDisplayName = "Access password for \(Self.serverDisplayName(server))"
        showVaultUnlock = true
    }

    private func expandRemoteSidebarItem(_ item: SidebarItem, client: RemoteServerClient, vaultID: String) {
        guard item.children.isEmpty else { return }
        loadRemoteSidebarChildren(of: item, client: client, vaultID: vaultID)
    }

    private func loadRemoteSidebarChildren(of item: SidebarItem, client: RemoteServerClient, vaultID: String) {
        let itemID = item.id
        let vaultURL = item.url
        let source = RemoteVaultSource(client: client, vaultID: vaultID, vaultName: "", currentPath: item.vaultPath ?? "")
        Task {
            guard let dirs = try? await source.listSubdirectories() else { return }
            let children = dirs.map { SidebarItem(name: $0.name, url: vaultURL, vaultPath: $0.relativePath, children: []) }
            serverSidebarItems = serverSidebarItems.map { updateChildren(in: $0, parentID: itemID, children: children) }
        }
    }

    /// Re-lists the sidebar folders under a remote source's current folder, e.g. after mkdir.
    private func refreshRemoteVaultSidebar(_ remote: RemoteVaultSource) {
        let key = RemoteLocation.passwordKey(server: remote.client.baseURL.absoluteString, vaultID: remote.vaultID)
        guard let item = findItem(in: serverSidebarItems, where: {
            $0.url.absoluteString == key && $0.vaultPath == remote.currentPath
        }) else { return }
        loadRemoteSidebarChildren(of: item, client: remote.client, vaultID: remote.vaultID)
    }

    private func findItem(in items: [SidebarItem], where match: (SidebarItem) -> Bool) -> SidebarItem? {
        for item in items {
            if match(item) { return item }
            if let found = findItem(in: item.children, where: match) { return found }
        }
        return nil
    }

    private func deleteRemoteSidebarFolder(_ item: SidebarItem) {
        guard let location = RemoteLocation.parse(item.url), let vaultID = location.vaultID,
              let path = item.vaultPath, !path.isEmpty,
              let client = serverClients[location.server] else { return }
        Task {
            do {
                try await RemoteVaultSource(client: client, vaultID: vaultID, vaultName: "", currentPath: path)
                    .deleteCurrentDirectory()
                func remove(_ items: [SidebarItem]) -> [SidebarItem] {
                    items.filter { $0.id != item.id }.map { var copy = $0; copy.children = remove($0.children); return copy }
                }
                serverSidebarItems = remove(serverSidebarItems)
                if let current = mediaSource as? RemoteVaultSource, current.client === client,
                   current.vaultID == vaultID, current.currentPath == path || current.currentPath.hasPrefix(path + "/") {
                    let key = RemoteLocation.passwordKey(server: location.server, vaultID: vaultID)
                    showRemoteVault(client: client, vaultID: vaultID, key: key, path: "")
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Drag-and-drop where either end is a remote vault: a move within one
    /// remote vault, otherwise a streamed copy.
    private func handleRemoteTransferDrop(_ transfer: MediaTransfer, to sidebarItem: SidebarItem) {
        guard let destPath = sidebarItem.vaultPath else { return }

        let destSource: any WritableMediaSource
        if let location = RemoteLocation.parse(sidebarItem.url), let vaultID = location.vaultID,
           let client = serverClients[location.server] {
            destSource = RemoteVaultSource(client: client, vaultID: vaultID, vaultName: "", currentPath: destPath,
                                           cache: remoteCaches[RemoteLocation.passwordKey(server: location.server, vaultID: vaultID)])
        } else if let bridge = vaultBridges[sidebarItem.url.path] {
            destSource = VaultSource(bridge: bridge, currentPath: destPath)
        } else {
            return
        }

        let ext = (transfer.itemRelativePath as NSString).pathExtension.lowercased()
        let mediaType: MediaType = SupportedFormats.videoExtensions.contains(ext) ? .video : .image
        let sourceSource: any MediaSource
        let sourceItem: MediaItem
        // Set when the Go engine can read the source itself, for a copy into a
        // local vault that retries and resumes.
        var engineSource: EngineCopySource?
        if let location = URL(string: transfer.sourceRootPath).flatMap(RemoteLocation.parse),
           let vaultID = location.vaultID, let client = serverClients[location.server] {
            if transfer.sourceRootPath == sidebarItem.url.absoluteString,
               let item = mediaItems.first(where: { $0.url.path == transfer.itemRelativePath }) {
                moveItem(item, to: destPath)
                return
            }
            let cache = remoteCaches[RemoteLocation.passwordKey(server: location.server, vaultID: vaultID)]
            sourceSource = RemoteVaultSource(client: client, vaultID: vaultID, vaultName: "", cache: cache)
            sourceItem = MediaItem(name: (transfer.itemRelativePath as NSString).lastPathComponent,
                                   url: RemoteVaultSource.itemURL(transfer.itemRelativePath), mediaType: mediaType)
            if let cache { engineSource = .vault(cache, transfer.itemRelativePath) }
        } else if transfer.isVault, let bridge = vaultBridges[transfer.sourceRootPath] {
            sourceSource = VaultSource(bridge: bridge, currentPath: "")
            sourceItem = MediaItem(name: (transfer.itemRelativePath as NSString).lastPathComponent,
                                   url: RemoteVaultSource.itemURL(transfer.itemRelativePath), mediaType: mediaType)
            engineSource = .vault(bridge, transfer.itemRelativePath)
        } else if !transfer.isVault {
            let rootURL = URL(fileURLWithPath: transfer.sourceRootPath)
            sourceSource = FolderSource(rootURL: rootURL)
            sourceItem = MediaItem(url: rootURL.appendingPathComponent(transfer.itemRelativePath))
            engineSource = .file(sourceItem.url)
        } else {
            return
        }

        let name = (transfer.itemRelativePath as NSString).lastPathComponent
        let fullPath = destPath.isEmpty ? name : "\(destPath)/\(name)"
        let engineCopySource = engineSource
        let job = TransferCenter.Job(name: name) { reporter in
            try await Self.copyFile(from: sourceSource, item: sourceItem, engine: engineCopySource,
                                    to: destSource, at: fullPath, reporter: reporter)
        }
        transfers.start(destination: sidebarItem.name, jobs: [job]) { [weak self] batch in
            self?.copiesFinished(batch, fallback: destSource)
        }
    }

    // MARK: - Engine copies and offline caching

    enum EngineCopySource: Sendable {
        case file(URL)
        case vault(GocryptfsBridge, String)

        func size() throws -> Int64 {
            switch self {
            case .file(let url):
                return (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            case .vault(let bridge, let path):
                return try bridge.fileSize(path: path)
            }
        }
    }

    /// Copies one file by the most fault-tolerant route the two ends allow.
    nonisolated static func copyFile(from source: any MediaSource, item: MediaItem, engine: EngineCopySource?,
                                     to dest: any WritableMediaSource, at destPath: String,
                                     reporter: TransferReporter) async throws {
        let bridge = (dest as? VaultSource)?.bridge ?? (dest as? DriveVaultSource)?.bridge
            ?? (dest as? RemoteVaultSource)?.engineBridge
        if let engine, let bridge {
            // Asking for the size must not fail a copy the engine would retry.
            if let size = try? await source.fileSize(for: item) {
                reporter.report(done: 0, total: size)
                try await checkDestination(dest, destPath, sourceSize: size)
            }
            try await engineCopy(engine, into: bridge, at: destPath, reporter: reporter)
            return
        }

        let sizeOnce = SizeOnce()
        try await TransferRetry.run(reporter: reporter, landed: {
            guard let size = sizeOnce.value else { return false }
            return await dest.existingFileSize(at: destPath) == size
        }) {
            let size = try await source.fileSize(for: item)
            if sizeOnce.set(size) {
                reporter.report(done: 0, total: size)
                try await checkDestination(dest, destPath, sourceSize: size)
            }
            let chunks = source.readChunks(for: item, chunkSize: 1_048_576)
            try await dest.writeChunks(reporter.counting(chunks, total: size), to: destPath, totalSize: size)
        }
    }

    /// Re-running a batch must not redo or fail the files that made it last
    /// time. A file of another size under the same name is someone else's.
    nonisolated static func checkDestination(_ dest: any WritableMediaSource, _ path: String,
                                             sourceSize: Int64) async throws {
        guard let existing = await dest.existingFileSize(at: path) else { return }
        if existing == sourceSize { throw TransferSkip(size: existing) }
        throw TransferConflict(name: (path as NSString).lastPathComponent)
    }

    /// The source's size, kept from the first attempt that learned it.
    private final class SizeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var size: Int64?

        var value: Int64? { lock.withLock { size } }

        /// True the first time only.
        func set(_ value: Int64) -> Bool {
            lock.withLock {
                guard size == nil else { return false }
                size = value
                return true
            }
        }
    }

    /// Copies one file into a local or Drive vault through the Go engine.
    /// Reads that fail transiently (a network share, a remote server) are
    /// retried with backoff and resume where they stopped, and the file
    /// appears only once every byte is in.
    nonisolated static func engineCopy(_ from: EngineCopySource, into dest: GocryptfsBridge, at destPath: String,
                                       reporter: TransferReporter) async throws {
        let report: @Sendable (Int64, Int64, Int64) -> Void = { reporter.report(done: $0, total: $1, retries: $2) }
        switch from {
        case .file(let url):
            try await GocryptfsTransfer.copyFile(url, into: dest, at: destPath, onProgress: report)
        case .vault(let source, let path):
            try await GocryptfsTransfer.copy(from: source, path: path, into: dest, at: destPath, onProgress: report)
        }
    }

    /// Opens the remote vault a second time in ciphertext mode with a file
    /// cache, on the client's engine connection (logged in already on a
    /// client-decrypt server). It costs a key derivation and a round trip, so
    /// it runs in the background; the current remote source picks it up when
    /// it is ready.
    private func openRemoteCache(server: String, vaultID: String, password: String, key: String) {
        guard remoteCaches[key] == nil, let client = serverClients[server] else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let bridge = try? await client.openVault(vaultID: vaultID, password: password,
                                                           cacheDir: GocryptfsNetworkCache.directory) else { return }
            await self?.adoptRemoteCache(bridge, server: server, vaultID: vaultID, key: key)
        }
    }

    private func adoptRemoteCache(_ bridge: GocryptfsBridge, server: String, vaultID: String, key: String) {
        guard unlockedRemoteVaults.contains(key) else { return }
        remoteCaches[key] = bridge
        if let current = mediaSource as? RemoteVaultSource, current.cache == nil,
           current.vaultID == vaultID, current.client.baseURL.absoluteString == server {
            mediaSource = current.withCache(bridge)
            cacheRevision += 1
        }
    }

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
