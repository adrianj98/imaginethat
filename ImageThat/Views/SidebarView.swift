import SwiftUI

public struct SidebarView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var cameras = CameraBridge.shared
    @State private var dragTargetID: UUID?

    public init() {}

    public var body: some View {
        List(selection: $appState.selectedSidebarItem) {
            favoritesSection
            camerasSection
            ForEach(appState.sidebarGroups) { group in
                Section(group.title) {
                    OutlineGroup(group.items, children: \.optionalChildren) { item in
                        folderRow(item)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Folders")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    appState.setupType = nil
                    appState.showAddSource = true
                } label: {
                    Label("Add Source", systemImage: "plus.circle")
                        .font(.system(size: 13))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)

                if appState.isVaultOpen {
                    Label("Decrypted in memory only", systemImage: "lock")
                        .font(.system(size: 11))
                        .foregroundStyle(Glass.label)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .sheet(isPresented: $appState.showAddSource) {
            AddSourceSheet()
                .environmentObject(appState)
        }
        .onChange(of: appState.selectedSidebarItem) { _, newValue in
            guard let item = newValue else { return }
            appState.sidebarSelectionChanged(item)
        }
    }

    @ViewBuilder
    private var favoritesSection: some View {
        if !appState.favorites.isEmpty {
            Section("Favorites") {
                ForEach(appState.favorites) { item in
                    Label(item.name, systemImage: "folder")
                        .tag(item)
                        .padding(.vertical, 4)
                        .padding(.horizontal, 6)
                        .contextMenu {
                            Button("Remove from Favorites", role: .destructive) {
                                appState.removeFavorite(item)
                            }
                        }
                }
            }
        }
    }

    /// Shown while a camera is in reach, or when Bluetooth needs attention.
    @ViewBuilder
    private var camerasSection: some View {
        if !cameras.cameras.isEmpty || cameras.bluetoothProblem != nil || !cameras.bluetoothOn {
            Section("Cameras") {
                ForEach(cameras.cameras) { camera in
                    Button {
                        appState.selectCamera(camera.id)
                    } label: {
                        Label(camera.name, systemImage: camera.recording ? "record.circle" : "camera")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(camera.bluetooth || camera.wifi ? 1 : 0.45)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                    .background(appState.selectedCameraID == camera.id ? Color.accentColor.opacity(0.2) : Color.clear)
                    .cornerRadius(6)
                }
                if let problem = cameras.bluetoothProblem {
                    Text(problem)
                        .font(.system(size: 11))
                        .foregroundStyle(Glass.label)
                        .padding(.horizontal, 6)
                }
                if cameras.cameras.isEmpty {
                    // Without Bluetooth a camera is found on its own Wi-Fi.
                    Button("Find Camera on Wi-Fi") { cameras.watchWiFi(true) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                }
            }
        }
    }

    private func icon(for item: SidebarItem) -> String {
        if item.status == .locked || (item.isVaultRoot && !appState.isVaultOpen(item)) { return "lock.shield" }
        return item.icon ?? (item.children.isEmpty ? "folder" : "folder.fill")
    }

    @ViewBuilder
    private func folderRow(_ item: SidebarItem) -> some View {
        Label(item.name, systemImage: icon(for: item))
            .tag(item)
            .opacity(item.status == .offline ? 0.45 : 1)
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(dragTargetID == item.id ? Color.accentColor.opacity(0.2) : Color.clear)
            .cornerRadius(6)
            .dropDestination(for: MediaTransfer.self) { transfers, _ in
                defer { dragTargetID = nil }
                guard let transfer = transfers.first else { return false }
                return appState.handleTransferDrop(transfer, to: item)
            } isTargeted: { isTargeted in
                dragTargetID = isTargeted ? item.id : nil
            }
            .dropDestination(for: URL.self) { urls, _ in
                defer { dragTargetID = nil }
                return appState.dropFiles(urls, onto: item)
            } isTargeted: { isTargeted in
                dragTargetID = isTargeted ? item.id : nil
            }
            .contextMenu {
                folderRowContextMenu(item)
            }
    }

    @ViewBuilder
    private func folderRowContextMenu(_ item: SidebarItem) -> some View {
        if item.localPath != nil {
            Button("Add to Favorites") {
                appState.addFavorite(url: item.url)
            }
        }
        if canDelete(item) {
            Divider()
            Button("Delete Folder", role: .destructive) {
                appState.deleteSidebarFolder(item)
            }
        }
        if item.removable, let row = appState.row(for: item) {
            Divider()
            Button("Remove from Sidebar", role: .destructive) {
                appState.removeSource(row: row)
            }
        }
    }

    /// Subfolders in a vault or on a network source. Folders on this Mac are
    /// left to Finder, and a vault folder is not deleted from here.
    private func canDelete(_ item: SidebarItem) -> Bool {
        !item.path.isEmpty && !item.isVaultRoot && (item.vaultPath != nil || item.localPath == nil)
    }
}

extension SidebarItem {
    public var optionalChildren: [SidebarItem]? {
        children.isEmpty ? nil : children
    }
}
