import SwiftUI

/// A folder in the grid: a few of its photos and what it holds, or a plain
/// icon for an empty folder or a vault that is still locked.
struct FolderCell: View {
    @EnvironmentObject var appState: AppState
    let tile: FolderTile
    @State private var preview: FolderPreview?

    private var isVault: Bool {
        if case .vault = tile.target { return true }
        return false
    }

    var body: some View {
        Button { appState.openFolder(tile) } label: { content }
            .buttonStyle(.plain)
            .help(tile.name)
            .accessibilityLabel(isVault ? "Vault \(tile.name)" : "Folder \(tile.name)")
            .task(id: tile.id, priority: .utility) {
                preview = await appState.folderPreview(for: tile)
            }
    }

    private var content: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.accentColor.opacity(0.1))

            VStack(spacing: 8) {
                artwork
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 3) {
                    Text(tile.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    counts
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(height: 14)
                }
            }
            .padding(10)
        }
        .aspectRatio(1, contentMode: .fit)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private var artwork: some View {
        if let images = preview?.images, !images.isEmpty {
            // Two by two, leaving the unused places empty.
            VStack(spacing: 4) {
                ForEach(0..<2, id: \.self) { row in
                    HStack(spacing: 4) {
                        ForEach(0..<2, id: \.self) { column in
                            let i = row * 2 + column
                            Color.black.opacity(0.05)
                                .overlay {
                                    if i < images.count {
                                        Image(nsImage: images[i]).resizable().scaledToFill()
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 22, height: 22)
                    .background(.regularMaterial, in: Circle())
                    .padding(4)
            }
        } else {
            Image(systemName: isVault ? "lock.shield.fill" : "folder.fill")
                .font(.system(size: 52))
                .foregroundStyle(Color.accentColor)
        }
    }

    @ViewBuilder
    private var counts: some View {
        if isVault {
            Label("Vault", systemImage: "lock.fill")
        } else if let preview {
            HStack(spacing: 8) {
                if preview.folders > 0 { count(preview.folders, "folder") }
                if preview.photos > 0 { count(preview.photos, "photo") }
                if preview.videos > 0 { count(preview.videos, "video") }
                if preview.folders + preview.photos + preview.videos == 0 { Text("Empty") }
            }
        }
    }

    private func count(_ n: Int, _ symbol: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
            Text("\(n)")
        }
    }
}
