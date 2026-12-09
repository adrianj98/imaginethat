import SwiftUI

/// Picks the folder of a vault or Drive to move a file to.
struct MoveSheet: View {
    @EnvironmentObject var appState: AppState
    let item: MediaItem
    let source: any MediaSource

    private struct Folder: Hashable {
        let name: String
        let path: String
    }

    /// From the top folder to the one shown.
    @State private var trail: [Folder]
    @State private var folders: [SubdirectoryEntry]?
    @State private var problem: String?

    init(item: MediaItem, source: any MediaSource) {
        self.item = item
        self.source = source
        var trail = [Folder(name: source.rootDisplayName, path: source is GoogleDriveSource ? "root" : "")]
        // Starts in the file's own folder. Drive's are ids, so it starts at the top.
        if !(source is GoogleDriveSource) {
            var path = ""
            for part in source.currentPath.split(separator: "/") {
                path = path.isEmpty ? String(part) : "\(path)/\(part)"
                trail.append(Folder(name: String(part), path: path))
            }
        }
        _trail = State(initialValue: trail)
    }

    private var here: Folder { trail[trail.count - 1] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Move “\(item.name)”").font(.headline).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 8) {
                Button { trail.removeLast() } label: { Image(systemName: "chevron.left") }
                    .disabled(trail.count == 1)
                    .help("Up one folder")
                    .accessibilityLabel("Up one folder")
                Image(systemName: "folder.fill").foregroundStyle(.secondary)
                Text(here.name).fontWeight(.semibold).lineLimit(1)
            }
            list.frame(height: 260)
            HStack {
                Spacer()
                Button("Cancel") { appState.pendingMove = nil }.keyboardShortcut(.cancelAction)
                Button("Move Here") {
                    appState.pendingMove = nil
                    appState.moveItem(item, to: here.path)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(AppState.isCurrentFolder(here.path, of: source))
            }
        }
        .padding(20)
        .frame(width: 380)
        .task(id: here) {
            folders = nil
            problem = nil
            do {
                let found = try await source.source(at: here.path).listSubdirectories()
                if !Task.isCancelled { folders = found }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private var list: some View {
        if let problem {
            Text(problem).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let folders {
            if folders.isEmpty {
                Text("No folders in here").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(folders, id: \.relativePath) { folder in
                            Button { trail.append(Folder(name: folder.name, path: folder.relativePath)) } label: {
                                HStack {
                                    Image(systemName: "folder")
                                    Text(folder.name).lineLimit(1)
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 30)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
