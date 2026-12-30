import SwiftUI
import UniformTypeIdentifiers

public struct BrowserView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var shortcuts = ShortcutManager.shared
    @State private var showNewFolderDialog = false
    @State private var newFolderName = ""
    @State private var searchText = ""
    @AppStorage("browserShowInfo") private var showInfo = true
    @State private var selectedPreview: NSImage?

    private let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 12)
    ]

    /// Items matching the search, with their index in `appState.mediaItems`.
    private var visibleItems: [(index: Int, item: MediaItem)] {
        appState.mediaItems.enumerated()
            .filter { entry in
                let tags = appState.tags(for: entry.element)
                guard appState.tagFilter.allows(tags) else { return false }
                return searchText.isEmpty || entry.element.name.localizedCaseInsensitiveContains(searchText)
                    || tags.labels.contains { $0.localizedCaseInsensitiveContains(searchText) }
            }
            .map { (index: $0.offset, item: $0.element) }
    }

    /// Folders can't be scored or labelled, so a filter hides them.
    private var visibleFolders: [FolderTile] {
        guard !appState.tagFilter.isOn else { return [] }
        return appState.folderTiles.filter { searchText.isEmpty || $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    public init() {}

    public var body: some View {
        ZStack(alignment: .top) {
            Glass.lightCanvas.ignoresSafeArea()

            ScrollView {
              VStack(spacing: 0) {
                Color.clear.frame(height: 76)
                LabelMatches(searchText: $searchText)
                    .padding(.leading, 16)
                    .padding(.trailing, showInfo ? 300 : 16)
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(visibleFolders) { FolderCell(tile: $0) }
                    ForEach(visibleItems, id: \.item.id) { entry in
                        ThumbnailCell(item: entry.item, index: entry.index)
                            .onTapGesture(count: 2) {
                                appState.enterDetail(at: entry.index)
                            }
                            .onTapGesture(count: 1) {
                                appState.selectedIndex = entry.index
                            }
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, showInfo ? 300 : 16)
                .padding(.bottom, 24)
              }
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard appState.mediaSource is WritableMediaSource else { return false }
                appState.importFiles(urls, into: appState.mediaSource)
                return true
            } isTargeted: { _ in }
            .contextMenu {
                if appState.mediaSource is VaultSource {
                    Button("New Folder") {
                        showNewFolderDialog = true
                    }
                }
            }

            if appState.tagFilter.isOn, visibleItems.isEmpty {
                VStack(spacing: 10) {
                    Text("No files match the filter").foregroundStyle(.secondary)
                    Button("Clear Filter") { appState.tagFilter = TagFilter() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            header
                .padding(.top, 16)
                .padding(.leading, 16)
                .padding(.trailing, showInfo ? 300 : 16)

            if showInfo, let item = appState.selectedItem {
                ItemInfoCard(item: item, preview: selectedPreview,
                             footnote: appState.source(for: item) is VaultSource ? "Decrypted in memory only" : nil)
                    .frame(width: 268)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .task(id: "\(item.id)-\(appState.thumbnailRevisions[item.id] ?? 0)") {
                        selectedPreview = nil
                        selectedPreview = await appState.loadThumbnail(for: item, size: CGSize(width: 200, height: 200))
                    }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.return) {
            guard appState.selectedItem != nil else { return .ignored }
            appState.viewMode = .detail
            return .handled
        }
        .onKeyPress(phases: .down) { appState.scoreKey($0) }
        .alert("New Folder", isPresented: $showNewFolderDialog) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") {
                appState.createFolder(named: newFolderName)
                newFolderName = ""
            }
            Button("Cancel", role: .cancel) {
                newFolderName = ""
            }
        }
    }

    // MARK: - Floating toolbar

    private var header: some View {
        HStack(spacing: 10) {
            SidebarToggle()

            if appState.canGoUp {
                HStack(spacing: 2) {
                    GlassIconButton(systemImage: "chevron.left", help: "Go Up") { appState.goUp() }
                }
                .padding(.horizontal, 4)
                .glassCapsule()
            }

            breadcrumb
                .padding(.horizontal, 14)
                .glassCapsule()

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Glass.label)
                TextField("Search", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
            }
            .padding(.horizontal, 14)
            .frame(width: 200)
            .glassCapsule()

            HStack(spacing: 2) {
                if appState.canTag || appState.mediaSource is TagResultsSource { filterMenu }
                if appState.mediaSource is WritableMediaSource {
                    GlassIconButton(systemImage: "square.and.arrow.down", help: "Import") { importFiles() }
                    GlassIconButton(systemImage: "folder.badge.plus", help: "New Folder") { showNewFolderDialog = true }
                    if let item = appState.selectedItem {
                        GlassIconButton(systemImage: "folder", help: "Move \(item.name)") { appState.requestMove(item) }
                        GlassIconButton(systemImage: "trash", help: "Delete \(item.name)") { appState.pendingDelete = item }
                    }
                }
                GlassIconButton(systemImage: "sidebar.right", help: showInfo ? "Hide Info" : "Show Info", isOn: showInfo) {
                    withAnimation(.easeOut(duration: 0.2)) { showInfo.toggle() }
                }
                .keyboardShortcut("i", modifiers: [.option, .command])
            }
            .padding(.horizontal, 4)
            .glassCapsule()
        }
        .frame(height: 48)
    }

    private var filterMenu: some View {
        Menu {
            Picker("Score", selection: $appState.tagFilter.minScore) {
                Text("Any Score").tag(0)
                ForEach(1...5, id: \.self) { n in
                    Text(String(repeating: "★", count: n) + (n < 5 ? " or more" : "")).tag(n)
                }
            }
            .pickerStyle(.inline)
            Picker("Label", selection: $appState.tagFilter.label) {
                Text("Any Label").tag(String?.none)
                ForEach(appState.knownLabels, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            .pickerStyle(.inline)
            if appState.tagFilter.isOn, !(appState.mediaSource is TagResultsSource) {
                Divider()
                Button("Show Matches from Everywhere") { appState.showEverywhere(appState.tagFilter) }
            }
        } label: {
            Image(systemName: appState.tagFilter.isOn ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .foregroundStyle(appState.tagFilter.isOn ? Color.accentColor : Color.primary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 32, height: 32)
        .help("Filter by score or label")
        .accessibilityLabel("Filter by score or label")
    }

    private var breadcrumb: some View {
        let source = appState.mediaSource
        let components = (source?.currentPath ?? "").split(separator: "/").map(String.init)
        let root = source?.rootDisplayName ?? ""
        let title = components.last ?? root
        let parent = components.count > 1 ? components[components.count - 2] : (components.isEmpty ? nil : root)
        let itemCount = appState.folderTiles.count + appState.mediaItems.count
        return HStack(spacing: 6) {
            if let parent, !parent.isEmpty {
                Text(parent).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
            Text(itemCount == 1 ? "1 item" : "\(itemCount) items")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.leading, 6)
                .fixedSize()
            if let results = source as? TagResultsSource, results.unreachableFolders > 0 {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(results.unreachableFolders == 1 ? "1 folder couldn't be read, so its files are missing here"
                          : "\(results.unreachableFolders) folders couldn't be read, so their files are missing here")
            }
        }
    }

    private func importFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose photos and videos to import"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        appState.importFiles(panel.urls, into: appState.mediaSource)
    }
}

/// Whether a file is on this Mac: whole, partly (a video watched part-way) or
/// only on the server.
private struct CacheBadge: View {
    let fraction: Double

    private var look: (icon: String, text: String) {
        // Rounding can leave a whole file a hair under 1.
        if fraction > 0.9999 { return ("checkmark.circle.fill", "Cached on this Mac") }
        if fraction > 0 { return ("circle.lefthalf.filled", "\(max(1, Int(fraction * 100)))% cached on this Mac") }
        return ("cloud", "Not cached")
    }

    var body: some View {
        Image(systemName: look.icon)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(fraction > 0.9999 ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))
            .frame(width: 22, height: 22)
            .background(.regularMaterial, in: Circle())
            .help(look.text)
            .accessibilityLabel(look.text)
    }
}

public struct ThumbnailCell: View {
    @EnvironmentObject var appState: AppState
    public let item: MediaItem
    public let index: Int
    @State private var thumbnail: NSImage?
    @State private var thumbnailLoadFailed = false
    @State private var lastItemID: MediaItem.ID?
    @State private var lastRevision = 0
    /// How much of the file is cached on this Mac; nil where nothing is cached (a local folder).
    @State private var cachedFraction: Double?

    private var isSelected: Bool { appState.selectedIndex == index }

    public init(item: MediaItem, index: Int = 0) {
        self.item = item
        self.index = index
    }

    var cellContent: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.05))

            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            } else if thumbnailLoadFailed {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .bottomLeading) {
            if item.mediaType == .video {
                Image(systemName: "play.fill")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 22, height: 22)
                    .background(.regularMaterial, in: Circle())
                    .padding(10)
            } else if appState.editedItems.contains(item.id) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 22, height: 22)
                    .background(.regularMaterial, in: Circle())
                    .padding(10)
                    .help("Edited")
                    .accessibilityLabel("Edited")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            let tags = appState.tags(for: item)
            if !tags.isEmpty {
                HStack(spacing: 4) {
                    if tags.score > 0 { Label("\(tags.score)", systemImage: "star.fill").labelStyle(.titleAndIcon) }
                    if !tags.labels.isEmpty { Image(systemName: "tag.fill") }
                }
                .font(.system(size: 10, weight: .bold))
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(.regularMaterial, in: Capsule())
                .padding(10)
                .help(tags.labels.joined(separator: ", "))
            }
        }
        .overlay(alignment: .topLeading) {
            if let cachedFraction { CacheBadge(fraction: cachedFraction).padding(10) }
        }
        .overlay(alignment: .topTrailing) {
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.accentColor))
                    .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 2))
                    .padding(10)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 3)
        )
        .shadow(color: .black.opacity(isSelected ? 0.18 : 0.08), radius: isSelected ? 12 : 1.5, y: isSelected ? 8 : 1)
        .scaleEffect(isSelected ? 0.97 : 1)
        .animation(.easeOut(duration: 0.16), value: isSelected)
        .help(item.name)
        .accessibilityLabel(item.name)
        .contextMenu {
            if appState.mediaSource is TagResultsSource {
                Button("Show in Folder") { appState.showInFolder(item) }
            }
            if appState.offlineCaching(for: item) != nil {
                Button("Cache File") {
                    appState.cacheFile(item)
                }
                .disabled(appState.isCaching(item))
            }
            if appState.source(for: item) is WritableMediaSource {
                Button("Move…") { appState.requestMove(item) }
                Button("Delete…", role: .destructive) { appState.pendingDelete = item }
            }
        }
    }

    public var body: some View {
        Group {
            if let transfer = MediaTransfer(for: item, source: appState.source(for: item)) {
                cellContent.draggable(transfer)
            } else {
                cellContent
            }
        }
        // Drawing a photo's thumbnail can cache it, so look again after that.
        .task(id: "\(item.id)-\(appState.cacheRevision)-\(thumbnail != nil)", priority: .utility) {
            guard let source = appState.offlineCaching(for: item) else {
                cachedFraction = nil
                return
            }
            cachedFraction = CacheAhead.heldFraction(await source.cachedRanges(for: item))
        }
        .task(id: "\(item.id)-\(isSelected)-\(appState.thumbnailRevisions[item.id] ?? 0)", priority: isSelected ? .userInitiated : .utility) {
            let revision = appState.thumbnailRevisions[item.id] ?? 0
            if item.id != lastItemID || revision != lastRevision {
                thumbnail = nil
                thumbnailLoadFailed = false
                lastItemID = item.id
                lastRevision = revision
            }
            if thumbnail == nil && !thumbnailLoadFailed {
                let result = await appState.loadThumbnail(for: item, size: CGSize(width: 200, height: 200))
                if let result {
                    thumbnail = result
                } else {
                    thumbnailLoadFailed = true
                }
            }
        }
    }
}
