import SwiftUI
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
        didSet {
            dropPrefetched()
            folderHistory = []
            if mediaSource == nil { folderTiles = [] }
        }
    }
    @Published public var mediaItems: [MediaItem] = [] { didSet { updateFocus() } }
    /// The folders inside the one listed.
    @Published public private(set) var folderTiles: [FolderTile] = []
    private var folderPreviews: [FolderTile.ID: FolderPreview] = [:]
    /// The folders opened from the grid to get here, for Go Up.
    @Published private var folderHistory: [any MediaSource] = []
    /// History for a vault opened from the grid, taken up once it is unlocked.
    private var vaultReturn: (vault: URL, history: [any MediaSource])?
    @Published public var selectedIndex: Int = 0 { didSet { updateFocus() } }
    /// Counts a photo's edits, so its thumbnail is drawn again.
    @Published public private(set) var thumbnailRevisions: [MediaItem.ID: Int] = [:]
    /// Photos known to have saved edits, for the badge in the grid.
    @Published public private(set) var editedItems: Set<MediaItem.ID> = []
    /// The user's scores and labels for the files listed.
    @Published public private(set) var tags: [URL: FileTags] = [:]
    @Published public var tagFilter = TagFilter()
    /// Tag changes are saved one after another.
    private var tagWork: Task<Void, Never>?
    private var tagsPending = 0
    private weak var tagsSource: AnyObject?
    /// Folders with a tag changed here, so a scan doesn't put back what it
    /// read before the change.
    private var editedTagFolders: Set<String> = []
    /// Tags of every folder seen, in all open places.
    private var tagIndex = TagIndex()
    private var tagPlaces: [String: TagPlace] = [TagPlace.localKey: .local]
    /// Every label in use, most used first, and how many files have a score.
    @Published public private(set) var allLabels: [LabelCount] = []
    @Published public private(set) var scoredCount = 0
    /// Scans under way.
    @Published public private(set) var tagScans = 0
    /// Folders scanned in this session, by place.
    private var scannedRoots: [String: [String]] = [:]
    private var tagIndexSaves: [String: Task<Void, Never>] = [:]
    private var tagIndexWrite: Task<Void, Never>?
    private var lastTagSync = Date.distantPast
    private var tagSyncTimer: Task<Void, Never>?
    /// The file Show in Folder is about to select.
    private var revealName: String?
    /// The file the user is being asked about deleting, or moving.
    @Published public var pendingDelete: MediaItem?
    @Published public var pendingMove: MediaItem?
    /// The last file deleted or moved away, so the viewer knows why it changed.
    private(set) var removedURL: URL?
    @Published public var viewMode: ViewMode = .grid { didSet { updateFocus() } }
    /// The file the engine fetches first: the one in the viewer.
    private var focused: (session: Int32, path: String)?
    /// Keeps focus changes in order, off the main thread.
    private let focusQueue = DispatchQueue(label: "com.imagethat.focus", qos: .userInitiated)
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
    private var imagePreloadCache: [MediaItem.ID: LoadedPhoto] = [:]
    /// The engine prefetch of the next video into the network cache.
    private var videoPrefetch: (id: MediaItem.ID, task: Task<Void, Never>)?
    /// Bumped whenever prefetched media is dropped, so a load that finishes
    /// afterwards is discarded instead of cached.
    private var prefetchGeneration = 0

    private static let lastFolderKey = "lastOpenedFolderURL"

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

    /// Called on launch: open path from CLI args, else restore last folder.
    public func restoreSession() {
        loadFavorites()
        loadSavedPasswords()
        restoreGoogleDriveSession()
        restoreServers()
        restoreTagIndex(.local)
        startTagSync()
        let args = CommandLine.arguments
        if args.count > 1 {
            let url = URL(fileURLWithPath: args[1])
            openDirectory(url: url)
        } else if let url = AppSettings.shared.url(forKey: Self.lastFolderKey) {
            openDirectory(url: url)
        }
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

    /// Tells the engine which file is on screen, so that its downloads go
    /// before thumbnails, prefetching, caching and copies.
    private func updateFocus() {
        var bridge: GocryptfsBridge?
        var path = ""
        if viewMode == .detail, mediaItems.indices.contains(selectedIndex) {
            path = mediaItems[selectedIndex].url.path
            switch source(for: mediaItems[selectedIndex]) {
            case let source as RemoteVaultSource: bridge = source.cache
            case let source as DriveVaultSource: bridge = source.bridge
            case let source as VaultSource: bridge = source.bridge
            default: break
            }
        }
        if let bridge {
            if let focused, focused == (bridge.sessionID, path) { return }
            focused = (bridge.sessionID, path)
            focusQueue.async { bridge.focus(path: path) }
        } else if focused != nil {
            focused = nil
            focusQueue.async { GocryptfsBridge.clearFocus() }
        }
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
              let source = source(for: item) else { return }
        let generation = prefetchGeneration
        guard let photo = try? await LoadedPhoto.load(item, from: source),
              generation == prefetchGeneration else { return }
        // Only the latest prefetch is kept, so skipped images don't pile up.
        imagePreloadCache = [item.id: photo]
    }

    public func popPreloadedImage(for item: MediaItem) -> LoadedPhoto? {
        imagePreloadCache.removeValue(forKey: item.id)
    }

    /// Has the engine read the video's start and end into the network cache,
    /// so it opens and starts playing from disk. The same for every network
    /// transport; local vaults are already on disk and skip it. Kept on disk,
    /// it also survives going back and forth.
    private func prefetchVideo(_ item: MediaItem) {
        guard videoPrefetch?.id != item.id, let source = source(for: item) else { return }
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

    public func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder to browse"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        openDirectory(url: url)
    }

    /// Called from Cmd+O or toolbar — this is the only place that rebuilds the sidebar.
    public func openDirectory(url: URL) {
        if url.scheme == "gdrive" {
            navigateToGoogleDriveFolder(folderId: url.host ?? "root")
        } else if isVault(url) {
            tryUnlockVault(url: url, rebuildSidebar: true)
        } else {
            loadFolder(url: url, rebuildSidebar: true)
        }
    }

    /// Open a specific file from Finder, loading its parent folder and selecting the file
    public func openFile(url: URL) {
        let parentURL = url.deletingLastPathComponent()
        pendingSelectionName = url.lastPathComponent
        openDirectory(url: parentURL)
    }

    /// Called from sidebar selection — never rebuilds the sidebar, but lazily expands children.
    public func navigateToSidebarItem(_ item: SidebarItem) {
        if item.url.scheme == RemoteLocation.scheme {
            navigateToRemoteSidebarItem(item)
            return
        }
        if item.url.scheme == "gdrive" {
            expandGoogleDriveSidebarItem(item)
            if let vaultPath = item.vaultPath, let rootId = item.url.host {
                navigateToDriveVaultFolder(rootFolderId: rootId, path: vaultPath)
            } else {
                navigateToGoogleDriveFolder(folderId: item.url.host ?? "root")
            }
            return
        }

        // Lazily expand children in the sidebar if not yet loaded
        expandSidebarItem(item)

        if let vaultPath = item.vaultPath {
            // Look up the correct bridge for this vault (item.url is the vault root)
            guard let bridge = vaultBridges[item.url.path] else { return }
            if let current = mediaSource as? VaultSource, current.currentPath == vaultPath, current.bridge === bridge { return }
            let source = VaultSource(bridge: bridge, currentPath: vaultPath)
            self.mediaSource = source
            self.viewMode = .grid
            self.selectedIndex = 0
            loadMedia(from: source)
        } else {
            if let current = mediaSource as? FolderSource, current.rootURL == item.url { return }
            if isVault(item.url) {
                tryUnlockVault(url: item.url, rebuildSidebar: false)
            } else {
                loadFolder(url: item.url, rebuildSidebar: false)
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
        guard let source = source(for: item) as? WritableMediaSource else { return }
        Task {
            do {
                // Already there.
                guard !Self.isCurrentFolder(destinationPath, of: source) else { return }
                await tagWork?.value
                try await source.moveItem(item, to: destinationPath)
                self.removeFromList(item)
                if let store = source as? any FileTagStore { carryTags(of: item, from: store, to: store, destinationPath) }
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
                } else if source is GoogleDriveSource {
                    await self.buildGoogleDriveSidebar()
                } else if let remote = source as? RemoteVaultSource {
                    self.refreshRemoteVaultSidebar(remote)
                }
                self.reloadListing()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func deleteItem(_ item: MediaItem) {
        guard let source = source(for: item) as? WritableMediaSource else { return }
        Task {
            do {
                await tagWork?.value
                try await source.deleteItem(item)
                self.removeFromList(item)
                if let store = source as? any FileTagStore { carryTags(of: item, from: store, to: nil, "") }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Asks where to move `item`: any folder on this Mac for a plain folder's
    /// file, otherwise one in the same vault or Drive.
    public func requestMove(_ item: MediaItem) {
        guard let source = source(for: item) as? WritableMediaSource else { return }
        guard let folder = source as? FolderSource else {
            pendingMove = item
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = item.url.deletingLastPathComponent()
        panel.prompt = "Move"
        panel.message = "Choose where to move \(item.name)"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            guard destination.standardizedFileURL != item.url.deletingLastPathComponent().standardizedFileURL else { return }
            try folder.moveItem(item, toFolder: destination)
            removeFromList(item)
            carryTags(of: item, from: folder, to: FolderSource(rootURL: destination), "")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Scores and labels

    public var canTag: Bool { isSourceWritable && source(for: selectedItem) is any FileTagStore }

    public func tags(for item: MediaItem) -> FileTags { tags[item.url] ?? FileTags() }

    /// Every label used in this folder.
    public var knownLabels: [String] {
        var seen = Set<String>()
        return tags.values.flatMap(\.labels).filter { seen.insert($0.lowercased()).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Scores a file 1…5; its score again takes the score away.
    public func toggleScore(_ score: Int, for item: MediaItem) {
        let new = tags(for: item).score == score ? 0 : score
        updateTags(of: item) { $0.score = new }
    }

    public func addLabel(_ label: String, to item: MediaItem) {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return }
        // One spelling per label, however it was typed.
        let known = allLabels.first { $0.id == label.lowercased() }?.name ?? label
        updateTags(of: item) { if !$0.has(known) { $0.labels.append(known) } }
    }

    public func removeLabel(_ label: String, from item: MediaItem) {
        updateTags(of: item) { $0.labels.removeAll { $0 == label } }
    }

    /// Shown at once, then saved onto what the folder's file holds by then.
    private func updateTags(of item: MediaItem, _ change: @escaping @Sendable (inout FileTags) -> Void) {
        guard canTag, let listing = mediaSource, let store = source(for: item) as? any FileTagStore else { return }
        var shown = tags(for: item)
        change(&shown)
        tags[item.url] = shown
        let folder = store.currentPath
        queueTagWork {
            do {
                let saved = try await store.updateTags(of: item.name, in: folder, change)
                self.indexTags(saved, of: item.name, in: folder, store)
                if self.tagsPending == 1, self.isShowing(listing) { self.tags[item.url] = saved }
            } catch {
                self.errorMessage = "Couldn't save the score or labels: \(error.localizedDescription)"
                if self.isShowing(listing) { self.loadTags(from: listing) }
            }
        }
    }

    /// Takes a moved file's tags along, or drops a deleted one's.
    private func carryTags(of item: MediaItem, from: any FileTagStore, to: (any FileTagStore)?, _ folder: String) {
        tags[item.url] = nil
        let oldFolder = from.currentPath
        queueTagWork {
            do {
                let moved = try await from.loadTags(in: oldFolder).files[item.name]
                guard let moved else { return }
                if let to {
                    let saved = try await to.updateTags(of: item.name, in: folder) { $0 = moved }
                    self.indexTags(saved, of: item.name, in: folder, to)
                }
                try await from.updateTags(of: item.name, in: oldFolder) { $0 = FileTags() }
                self.indexTags(FileTags(), of: item.name, in: oldFolder, from)
            } catch {
                // A deleted file's leftover tags do no harm.
                if to != nil { self.errorMessage = "The file was moved, but not its score and labels: \(error.localizedDescription)" }
            }
        }
    }

    private func queueTagWork(_ work: @escaping @MainActor () async -> Void) {
        let previous = tagWork
        tagsPending += 1
        tagWork = Task {
            await previous?.value
            await work()
            tagsPending -= 1
        }
    }

    private func isShowing(_ source: any MediaSource) -> Bool {
        tagsSource === (source as AnyObject)
    }

    private func loadTags(from source: any MediaSource) {
        let same = isShowing(source)
        tagsSource = source as AnyObject
        if !same {
            tags = [:]
            tagFilter = TagFilter()
        }
        if let results = source as? TagResultsSource {
            tags = results.tags
            for (store, files) in results.freshTags {
                guard let (place, folder) = tagPlace(of: store, folder: store.currentPath) else { continue }
                Task { await scanned(files, in: folder, of: place) }
            }
            return
        }
        guard let store = source as? any FileTagStore else { return }
        let items = mediaItems
        Task {
            var found = FolderTags()
            repeat {
                await tagWork?.value
                guard let loaded = try? await store.loadTags(in: source.currentPath) else { return }
                found = loaded
            } while tagsPending > 0
            if let (place, folder) = tagPlace(of: store, folder: store.currentPath) {
                await scanned(found.files, in: folder, of: place)
                scanTags(place, from: folder)
            }
            guard isShowing(source) else { return }
            tags = Dictionary(items.compactMap { item in found.files[item.name].map { (item.url, $0) } },
                              uniquingKeysWith: { a, _ in a })
        }
    }

    // MARK: - Labels across all folders

    /// The source that reads and changes `item`. In a list of files from
    /// everywhere that is its own folder's; otherwise the one listed.
    public func source(for item: MediaItem?) -> (any MediaSource)? {
        guard let results = mediaSource as? TagResultsSource else { return mediaSource }
        return item.flatMap(results.home)
    }

    /// The source to keep `item` offline with, when it can be.
    public func offlineCaching(for item: MediaItem) -> (any OfflineCaching)? {
        guard let source = source(for: item) as? any OfflineCaching, source.canCache else { return nil }
        return source
    }

    private func draggedItem(_ transfer: MediaTransfer) -> MediaItem? {
        mediaItems.first {
            let own = MediaTransfer(for: $0, source: source(for: $0))
            return own?.itemRelativePath == transfer.itemRelativePath && own?.sourceRootPath == transfer.sourceRootPath
        }
    }

    /// Lists every file the filter allows, from all places opened so far.
    public func showEverywhere(_ filter: TagFilter) {
        let folders = tagIndex.matches(filter).compactMap { match -> TagResultsSource.Folder? in
            guard let place = tagPlaces[match.place] else { return nil }
            return .init(source: place.open(match.folder), files: match.files)
        }
        var history = folderHistory
        if let current = mediaSource, !(current is TagResultsSource) { history.append(current) }
        selectedSidebarItem = nil
        showVaultUnlock = false
        show(TagResultsSource(filter: filter, folders: folders), history: history)
    }

    /// Opens the folder of a file in the results, with the file selected.
    public func showInFolder(_ item: MediaItem) {
        guard let results = mediaSource as? TagResultsSource, let home = results.home(of: item) else { return }
        let history = folderHistory + [results]
        show(home, history: history)
        revealName = item.name
    }

    /// Keeps the index in step with the folders' own files, which other apps
    /// and devices change too: now and then, and on coming back to the app.
    private func startTagSync() {
        guard tagSyncTimer == nil else { return }
        syncKnownLocalFolders()
        lastTagSync = Date()
        tagSyncTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(900))
                self?.syncTagsIfDue()
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(appBecameActive),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func appBecameActive() { syncTagsIfDue() }

    private func syncTagsIfDue() {
        guard NSApp.isActive, Date().timeIntervalSince(lastTagSync) > 300 else { return }
        rescanTags()
    }

    /// Plain folders known from before but not opened in this session.
    private func syncKnownLocalFolders() {
        let roots = scannedRoots[TagPlace.localKey] ?? []
        let known = (tagIndex.places[TagPlace.localKey] ?? [:]).keys.filter { folder in
            !roots.contains { TagIndex.isInside(folder, $0) }
        }
        guard !known.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            for folder in known {
                let store = TagPlace.local.open(folder)
                if FileManager.default.fileExists(atPath: folder) {
                    guard let tags = try? await store.loadTags(in: "") else { continue }
                    await self?.scanned(tags.files, in: folder, of: .local)
                } else if !TagIndex.isInside(folder, "/Volumes") {
                    // A drive that isn't plugged in keeps its labels.
                    await self?.scanned([:], in: folder, of: .local)
                }
            }
        }
    }

    /// Sync Labels: also lists results again, which would be in the way
    /// when it happened by itself.
    public func syncLabelsNow() {
        rescanTags()
        if mediaSource is TagResultsSource, viewMode == .grid { reloadListing() }
    }

    /// Reads the tag files again of everything opened in this session.
    public func rescanTags() {
        guard tagScans == 0 else { return }
        lastTagSync = Date()
        if let source = mediaSource, !(source is TagResultsSource) { loadTags(from: source) }
        syncKnownLocalFolders()
        let roots = scannedRoots
        scannedRoots = [:]
        for (key, folders) in roots {
            guard let place = tagPlaces[key] else { continue }
            for folder in folders { scanTags(place, from: folder) }
        }
    }

    /// The place a tag file's folder is in, and its name there.
    private func tagPlace(of store: any FileTagStore, folder: String) -> (TagPlace, String)? {
        let path = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key: String
        let make: () -> TagPlace
        switch store {
        case let source as FolderSource:
            return (.local, TagPlace.localFolder(source.rootURL.appendingPathComponent(folder)))
        case let source as VaultSource:
            let bridge = source.bridge
            key = bridge.vaultPath.path
            make = { TagPlace(key: key, name: source.rootDisplayName, bridge: bridge) {
                VaultSource(bridge: bridge, currentPath: $0)
            } }
        case let source as DriveVaultSource:
            let bridge = source.bridge
            guard let id = driveVaultBridges.first(where: { $0.value === bridge })?.key else { return nil }
            key = "gdrive://\(id)"
            make = { TagPlace(key: key, name: source.rootDisplayName, bridge: bridge) {
                DriveVaultSource(bridge: bridge, currentPath: $0)
            } }
        case let source as RemoteVaultSource:
            let (client, id, name, cache) = (source.client, source.vaultID, source.vaultName, source.cache)
            key = RemoteLocation.passwordKey(server: client.baseURL.absoluteString, vaultID: id)
            make = { TagPlace(key: key, name: name, bridge: cache) {
                RemoteVaultSource(client: client, vaultID: id, vaultName: name, currentPath: $0, cache: cache)
            } }
        default:
            return nil
        }
        if let known = tagPlaces[key] { return (known, path) }
        let place = make()
        restoreTagIndex(place)
        return (place, path)
    }

    /// Takes a place up, with what was found in it last time.
    private func restoreTagIndex(_ place: TagPlace) {
        tagPlaces[place.key] = place
        guard let saved = TagIndexStore.load(place) else { return }
        tagIndex.restore(saved, of: place.key)
        countLabels()
    }

    private func forgetTagPlace(_ key: String) {
        guard let place = tagPlaces.removeValue(forKey: key) else { return }
        tagIndexSaves.removeValue(forKey: key)?.cancel()
        scannedRoots[key] = nil
        tagIndex.removePlace(key)
        TagIndexStore.remove(place)
        countLabels()
    }

    private func countLabels() {
        let labels = tagIndex.labels, scored = tagIndex.scoredCount
        if labels != allLabels { allLabels = labels }
        if scored != scoredCount { scoredCount = scored }
    }

    private func indexTags(_ tags: FileTags, of name: String, in folder: String, _ store: any FileTagStore) {
        guard let (place, folder) = tagPlace(of: store, folder: folder) else { return }
        editedTagFolders.insert(place.key + "\n" + folder)
        var files = tagIndex.places[place.key]?[folder] ?? [:]
        files[name] = tags.isEmpty ? nil : tags
        if tagIndex.set(files, in: folder, of: place.key) { tagIndexChanged(place) }
    }

    private func dropFromTagIndex(_ deleted: any FileTagStore) {
        guard let (place, folder) = tagPlace(of: deleted, folder: deleted.currentPath) else { return }
        if tagIndex.prune(place.key, under: folder, keep: { _ in false }) { tagIndexChanged(place) }
    }

    /// Counts and saves a moment later, so a scan's many finds do so once.
    private func tagIndexChanged(_ place: TagPlace) {
        guard tagIndexSaves[place.key] == nil else { return }
        tagIndexSaves[place.key] = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            tagIndexSaves[place.key] = nil
            countLabels()
            let folders = tagIndex.places[place.key] ?? [:]
            guard let current = tagPlaces[place.key] else { return }
            let previous = tagIndexWrite
            tagIndexWrite = Task.detached(priority: .utility) {
                await previous?.value
                try? TagIndexStore.save(folders, of: current)
            }
        }
    }

    /// Reads the tags of a vault, or of a plain folder and those in it, once a
    /// session: other devices may have changed them.
    private func scanTags(_ place: TagPlace, from folder: String) {
        let root = place.isLocal ? folder : ""
        if place.isLocal {
            // Not the whole disk or home folder: that is a lot, and macOS asks
            // about Desktop, Documents and Downloads one by one.
            let home = TagPlace.localFolder(FileManager.default.homeDirectoryForCurrentUser)
            guard !TagIndex.isInside(home, folder), folder != "/Volumes" else { return }
        }
        guard !(scannedRoots[place.key] ?? []).contains(where: { TagIndex.isInside(root, $0) }) else { return }
        scannedRoots[place.key, default: []].append(root)
        tagScans += 1
        Task.detached(priority: .utility) { [weak self] in
            let exists = await TagScan.run(place, root: root) { [weak self] folder, files in
                await self?.scanned(files, in: folder, of: place)
            }
            await self?.scanEnded(place, root: root, exists: exists)
        }
    }

    private func scanned(_ files: [String: FileTags], in folder: String, of place: TagPlace) async {
        var files = files
        let id = place.key + "\n" + folder
        // Read again if a tag was changed here meanwhile.
        while tagsPending > 0 || editedTagFolders.contains(id) {
            await tagWork?.value
            editedTagFolders.remove(id)
            let store = place.open(folder)
            guard let fresh = try? await store.loadTags(in: store.currentPath) else { return }
            files = fresh.files
        }
        guard tagPlaces[place.key] != nil else { return }
        if tagIndex.set(files, in: folder, of: place.key) { tagIndexChanged(place) }
    }

    private func scanEnded(_ place: TagPlace, root: String, exists: (@Sendable (String) -> Bool)?) {
        tagScans -= 1
        guard let exists, tagPlaces[place.key] != nil else { return }
        if tagIndex.prune(place.key, under: root, keep: exists) { tagIndexChanged(place) }
    }

    /// Whether a move to `path` would leave a file where it is.
    static func isCurrentFolder(_ path: String, of source: any MediaSource) -> Bool {
        if source is GoogleDriveSource, path == "root", source.currentPath.isEmpty { return true }
        let slash = CharacterSet(charactersIn: "/")
        return path.trimmingCharacters(in: slash) == source.currentPath.trimmingCharacters(in: slash)
    }

    /// Takes a deleted or moved file off the list; the one after it is selected.
    private func removeFromList(_ item: MediaItem) {
        guard let i = mediaItems.firstIndex(where: { $0.url == item.url }) else { return }
        dropPrefetched()
        removedURL = item.url
        mediaItems.remove(at: i)
        let selected = min(i < selectedIndex ? selectedIndex - 1 : selectedIndex, max(mediaItems.count - 1, 0))
        if selected != selectedIndex { selectedIndex = selected }
        if mediaItems.isEmpty, viewMode == .detail { exitDetail() }
    }

    public func deleteSidebarFolder(_ sidebarItem: SidebarItem) {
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
                self.dropFromTagIndex(source)
                self.buildVaultSidebar(bridge: bridge, rootName: bridge.vaultPath.lastPathComponent)
                // If we were viewing that folder, go back to root
                if let vaultSource = self.mediaSource as? VaultSource,
                   vaultSource.currentPath == vaultPath {
                    self.openDirectory(url: sidebarItem.url)
                } else {
                    reloadListing()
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
                try await Self.copy(.file(url), to: dest.copyEndpoint(forDestination: destPath), reporter: reporter)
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
    public func handleTransferDrop(_ transfer: MediaTransfer, to sidebarItem: SidebarItem) {
        if sidebarItem.url.scheme == RemoteLocation.scheme || RemoteLocation.parse(URL(string: transfer.sourceRootPath) ?? URL(fileURLWithPath: "/")) != nil {
            handleRemoteTransferDrop(transfer, to: sidebarItem)
            return
        }
        guard let destVaultPath = sidebarItem.vaultPath,
              let destBridge = vaultBridges[sidebarItem.url.path] else { return }
        let destSource = VaultSource(bridge: destBridge, currentPath: destVaultPath)

        // Same vault → move (preserve existing behaviour)
        if transfer.isVault && transfer.sourceRootPath == sidebarItem.url.path {
            guard let sourceItem = draggedItem(transfer) else { return }
            moveItem(sourceItem, to: destVaultPath)
            return
        }

        // Cross-source → copy in the Go engine
        let from: CopyEndpoint
        if transfer.isVault, let bridge = vaultBridges[transfer.sourceRootPath] {
            from = .vault(bridge, transfer.itemRelativePath)
        } else {
            from = .file(URL(fileURLWithPath: transfer.sourceRootPath).appendingPathComponent(transfer.itemRelativePath))
        }
        let destFileName = (transfer.itemRelativePath as NSString).lastPathComponent
        let destPath = destVaultPath.isEmpty ? destFileName : "\(destVaultPath)/\(destFileName)"
        let job = TransferCenter.Job(name: destFileName) { reporter in
            try await Self.copy(from, to: .vault(destBridge, destPath), reporter: reporter)
        }
        transfers.start(destination: sidebarItem.name, jobs: [job]) { [weak self] batch in
            self?.copiesFinished(batch, fallback: destSource)
        }
    }

    // MARK: - Directory navigation

    public var canGoUp: Bool {
        !folderHistory.isEmpty || parentPath != nil
    }

    /// The parent of a folder inside a vault, however it was reached.
    private var parentPath: String? {
        guard let source = mediaSource,
              source is VaultSource || source is DriveVaultSource || source is RemoteVaultSource,
              !source.currentPath.isEmpty else { return nil }
        return source.currentPath.split(separator: "/").dropLast().joined(separator: "/")
    }

    public func goUp() {
        var history = folderHistory
        if let previous = history.popLast() {
            show(previous, history: history)
        } else if let path = parentPath, let source = mediaSource {
            show(source.source(at: path), history: [])
        }
    }

    public func openFolder(_ tile: FolderTile) {
        guard let current = mediaSource else { return }
        let history = folderHistory + [current]
        // So that clicking the sidebar's selected row goes back to it.
        selectedSidebarItem = nil
        switch tile.target {
        case .vault(let url):
            vaultReturn = (url, history)
            tryUnlockVault(url: url, rebuildSidebar: false)
        case .folder(let source):
            if let drive = source as? GoogleDriveSource {
                openDriveFolder(drive, history: history)
            } else {
                show(source, history: history)
            }
        }
    }

    /// A Drive folder may turn out to be a vault, which has to be unlocked.
    private func openDriveFolder(_ source: GoogleDriveSource, history: [any MediaSource]) {
        let from = mediaSource as AnyObject?
        Task {
            var isVault = driveVaultBridges[source.folderId] != nil
            if !isVault {
                isVault = await GoogleDriveService.shared.findVaultRoot(forDescendant: source.folderId) != nil
            }
            if isVault {
                navigateToGoogleDriveFolder(folderId: source.folderId)
            } else if from === (mediaSource as AnyObject?) {
                show(source, history: history)
            }
        }
    }

    private func show(_ source: any MediaSource, history: [any MediaSource]) {
        // A tile or Go Up may hold a remote source made before the vault's
        // cache opened; without it there is no Cache File button.
        var source = source
        if let remote = source as? RemoteVaultSource, remote.cache == nil,
           let cache = remoteCaches[RemoteLocation.passwordKey(server: remote.client.baseURL.absoluteString,
                                                               vaultID: remote.vaultID)] {
            source = remote.withCache(cache)
        }
        mediaSource = source
        folderHistory = history
        viewMode = .grid
        selectedIndex = 0
        loadMedia(from: source)
    }

    /// Lists the folder again, after folders in it were added or removed.
    private func reloadListing() {
        if let source = mediaSource { loadMedia(from: source) }
    }

    nonisolated private static func folderTiles(in source: any MediaSource) async -> [FolderTile] {
        var tiles = ((try? await source.listSubdirectories()) ?? []).map { entry -> FolderTile in
            // A plain folder's child is rooted at itself, as from the sidebar.
            let child: any MediaSource
            if let folder = source as? FolderSource {
                child = FolderSource(rootURL: folder.rootURL.appendingPathComponent(entry.relativePath))
            } else {
                child = source.source(at: entry.relativePath)
            }
            return FolderTile(name: entry.name, target: .folder(child))
        }
        if let folder = source as? FolderSource {
            tiles += folder.vaultDirectories().map { FolderTile(name: $0.lastPathComponent, target: .vault($0)) }
        }
        return tiles.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Counts what a folder holds and draws up to four of its photos.
    public func folderPreview(for tile: FolderTile) async -> FolderPreview? {
        if let known = folderPreviews[tile.id] { return known }
        guard case .folder(let source) = tile.target,
              let items = try? await source.listMedia() else { return nil }
        var preview = FolderPreview()
        preview.photos = items.filter { $0.mediaType == .image }.count
        preview.videos = items.count - preview.photos
        preview.folders = (try? await source.listSubdirectories())?.count ?? 0
        for item in items.filter({ $0.mediaType == .image }).prefix(4) {
            if Task.isCancelled { return nil }
            if let drawn = await drawThumbnail(for: item, size: CGSize(width: 80, height: 80), source: source) {
                preview.images.append(drawn.image)
            }
        }
        folderPreviews[tile.id] = preview
        return preview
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
        source(for: selectedItem) is WritableMediaSource
    }

    public func invalidateThumbnail(for item: MediaItem) {
        thumbnailCache.remove(for: item.id)
        thumbnailRevisions[item.id, default: 0] += 1
        // A preload may hold the photo as it was before this edit.
        dropPrefetched()
    }

    public func insertMediaItem(_ item: MediaItem, after existing: MediaItem) {
        if let index = mediaItems.firstIndex(where: { $0.id == existing.id }) {
            let results = mediaSource as? TagResultsSource
            mediaItems.insert(results?.adopt(item, besides: existing) ?? item, at: index + 1)
        }
    }

    public func loadThumbnail(for item: MediaItem, size: CGSize) async -> NSImage? {
        // Decoded images for the visible grid (memory only)
        if let cached = thumbnailCache.get(for: item.id) {
            return cached
        }
        guard let source = source(for: item) else { return nil }
        let revision = thumbnailRevisions[item.id]
        guard let (image, isEdited) = await drawThumbnail(for: item, size: size, source: source) else { return nil }
        // Edited again meanwhile: this one is already out of date.
        if thumbnailRevisions[item.id] == revision {
            thumbnailCache.set(image, for: item.id)
            if isEdited != editedItems.contains(item.id) {
                if isEdited { editedItems.insert(item.id) } else { editedItems.remove(item.id) }
            }
        }
        return image
    }

    /// A thumbnail with the file's saved edits applied.
    private func drawThumbnail(for item: MediaItem, size: CGSize,
                               source: any MediaSource) async -> (image: NSImage, isEdited: Bool)? {
        guard var image = await originalThumbnail(for: item, size: size, source: source) else { return nil }
        // The caches below keep the original's preview; its edits go on top.
        var isEdited = false
        if let store = source as? EditRecipeStore,
           let saved = try? await store.loadEditRecipe(for: item),
           case let recipe = item.mediaType == .video ? saved.geometry : saved, !recipe.isIdentity,
           let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            isEdited = true
            let edited = await Task.detached(priority: .utility) { EditPixels(cg)?.render(recipe) }.value
            if let edited { image = NSImage(cgImage: edited, size: .zero) }
        }
        return (image, isEdited)
    }

    private func originalThumbnail(for item: MediaItem, size: CGSize, source: any MediaSource) async -> NSImage? {
        let maxEdge = Int(max(size.width, size.height) * 2) // retina

        // Vault sources: the engine's caches (encrypted memory, disk sealed
        //    with the vault key) and its own decoders for JPEG/PNG/GIF/WebP/BMP.
        let engine = Self.thumbnailer(for: source)
        if let engine,
           let jpeg = try? await BackgroundReads.run({ try engine.thumbnail(path: item.url.path, maxEdge: maxEdge) }),
           let image = NSImage(data: jpeg) {
            return image
        }

        // Otherwise render here (plain folders, Drive, remote servers; HEIC, RAW and
        //    video for vaults) and hand vault previews back to the engine.
        do {
            let thumb = try await source.loadThumbnail(for: item, size: size)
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
                if let pending = vaultReturn, pending.vault == url { folderHistory = pending.history }
                vaultReturn = nil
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
                async let folders = Self.folderTiles(in: source)
                let items = try await source.listMedia()
                let tiles = await folders
                loadingTask.cancel()
                // Only apply results if this is still the current load
                guard myGeneration == self.loadGeneration else { return }
                self.mediaItems = items
                self.folderPreviews = [:]
                self.folderTiles = tiles
                self.loadTags(from: source)
                if let name = self.revealName, let index = items.firstIndex(where: { $0.name == name }) {
                    self.selectedIndex = index
                }
                self.revealName = nil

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
                self.folderTiles = []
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
                let deleted = DriveVaultSource(bridge: bridge, currentPath: path)
                try await deleted.deleteCurrentDirectory()
                self.dropFromTagIndex(deleted)
                let parent = (path as NSString).deletingLastPathComponent
                self.refreshDriveVaultSidebar(bridge: bridge, path: parent == "." ? "" : parent)
                if let current = self.mediaSource as? DriveVaultSource, current.bridge === bridge,
                   current.currentPath == path || current.currentPath.hasPrefix(path + "/") {
                    self.navigateToDriveVaultFolder(rootFolderId: rootId, path: "")
                } else {
                    reloadListing()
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
                } else {
                    reloadListing()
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
    public let id = UUID()
    public let name: String
    public let url: URL
    public var children: [SidebarItem]
    /// For vault items: the relative path within the vault. nil for plain folders.
    public var vaultPath: String?

    public init(name: String, url: URL, children: [SidebarItem]) {
        self.name = name
        self.url = url
        self.children = children
        self.vaultPath = nil
    }

    public init(name: String, url: URL, vaultPath: String, children: [SidebarItem]) {
        self.name = name
        self.url = url
        self.children = children
        self.vaultPath = vaultPath
    }

    public static func == (lhs: SidebarItem, rhs: SidebarItem) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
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
        for key in tagPlaces.keys where URL(string: key).flatMap(RemoteLocation.parse)?.server == server { forgetTagPlace(key) }
        if mediaSource is TagResultsSource || (mediaSource as? RemoteVaultSource)?.client === client {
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
                let deleted = RemoteVaultSource(client: client, vaultID: vaultID, vaultName: "", currentPath: path)
                try await deleted.deleteCurrentDirectory()
                dropFromTagIndex(deleted)
                func remove(_ items: [SidebarItem]) -> [SidebarItem] {
                    items.filter { $0.id != item.id }.map { var copy = $0; copy.children = remove($0.children); return copy }
                }
                serverSidebarItems = remove(serverSidebarItems)
                if let current = mediaSource as? RemoteVaultSource, current.client === client,
                   current.vaultID == vaultID, current.currentPath == path || current.currentPath.hasPrefix(path + "/") {
                    let key = RemoteLocation.passwordKey(server: location.server, vaultID: vaultID)
                    showRemoteVault(client: client, vaultID: vaultID, key: key, path: "")
                } else {
                    reloadListing()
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
        let from: CopyEndpoint?
        if let location = URL(string: transfer.sourceRootPath).flatMap(RemoteLocation.parse),
           let vaultID = location.vaultID, let client = serverClients[location.server] {
            if transfer.sourceRootPath == sidebarItem.url.absoluteString,
               let item = draggedItem(transfer) {
                moveItem(item, to: destPath)
                return
            }
            let cache = remoteCaches[RemoteLocation.passwordKey(server: location.server, vaultID: vaultID)]
            let source = RemoteVaultSource(client: client, vaultID: vaultID, vaultName: "", cache: cache)
            from = source.copyEndpoint(for: MediaItem(name: (transfer.itemRelativePath as NSString).lastPathComponent,
                                                      url: RemoteVaultSource.itemURL(transfer.itemRelativePath),
                                                      mediaType: mediaType))
        } else if transfer.isVault, let bridge = vaultBridges[transfer.sourceRootPath] {
            from = .vault(bridge, transfer.itemRelativePath)
        } else if !transfer.isVault {
            from = .file(URL(fileURLWithPath: transfer.sourceRootPath).appendingPathComponent(transfer.itemRelativePath))
        } else {
            return
        }

        let name = (transfer.itemRelativePath as NSString).lastPathComponent
        let fullPath = destPath.isEmpty ? name : "\(destPath)/\(name)"
        let to = destSource.copyEndpoint(forDestination: fullPath)
        let job = TransferCenter.Job(name: name) { reporter in
            try await Self.copy(from, to: to, reporter: reporter)
        }
        transfers.start(destination: sidebarItem.name, jobs: [job]) { [weak self] batch in
            self?.copiesFinished(batch, fallback: destSource)
        }
    }

    // MARK: - Copies and offline caching

    /// A copy whose ends the engine can't name, such as a vault that isn't
    /// open any more.
    public struct CopyUnsupported: LocalizedError {
        public var errorDescription: String? { "This file can't be copied there" }
    }

    /// Copies one file in the Go engine, which retries and resumes through
    /// network trouble, commits only a whole file and checks the copy
    /// against its source. An identical file already there is reported as
    /// skipped; a different one is a conflict and is left alone.
    public nonisolated static func copy(_ from: CopyEndpoint?, to: CopyEndpoint?, reporter: TransferReporter) async throws {
        guard let from, let to else { throw CopyUnsupported() }
        let skipped = try await GocryptfsTransfer.copy(from: from, to: to) { done, total, retries, verifying in
            reporter.report(done: done, total: total, retries: retries, verifying: verifying)
        }
        if skipped { throw TransferSkip(size: reporter.total) }
    }

    /// Opens the remote vault a second time in ciphertext mode with a file
    /// cache, on the client's engine connection (logged in already on a
    /// client-decrypt server). It costs a key derivation and a round trip, so
    /// it runs in the background; the current remote source picks it up when
    /// it is ready.
    private func openRemoteCache(server: String, vaultID: String, password: String, key: String) {
        guard remoteCaches[key] == nil, let client = serverClients[server] else { return }
        // A client-decrypt server's vault is already open through the cache.
        if client.isClientDecrypt { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let bridge = try? await client.openVault(vaultID: vaultID, password: password,
                                                           cacheDir: GocryptfsNetworkCache.directory) else { return }
            await self?.adoptRemoteCache(bridge, server: server, vaultID: vaultID, key: key)
        }
    }

    private func adoptRemoteCache(_ bridge: GocryptfsBridge, server: String, vaultID: String, key: String) {
        guard unlockedRemoteVaults.contains(key) else { return }
        remoteCaches[key] = bridge
        // Now its index can be kept on disk, sealed by this session.
        if tagPlaces.removeValue(forKey: key) != nil, let client = serverClients[server],
           let (place, _) = tagPlace(of: RemoteVaultSource(client: client, vaultID: vaultID,
                                                           vaultName: Self.remoteVaultNames[key] ?? "Vault",
                                                           cache: bridge), folder: "") {
            tagIndexChanged(place)
        }
        if let current = mediaSource as? RemoteVaultSource, current.cache == nil,
           current.vaultID == vaultID, current.client.baseURL.absoluteString == server {
            let history = folderHistory
            mediaSource = current.withCache(bridge)
            folderHistory = history
            cacheRevision += 1
        }
    }

    public func isCaching(_ item: MediaItem) -> Bool { cacheProgress[item.url] != nil }

    /// Keeps a remote or Drive vault file on this Mac (as ciphertext), so it
    /// opens and plays without the network.
    public func cacheFile(_ item: MediaItem) {
        guard let source = offlineCaching(for: item), cacheProgress[item.url] == nil else { return }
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
        guard let source = offlineCaching(for: item) else { return }
        Task {
            await source.uncache(item)
            cacheRevision += 1
        }
    }
}
