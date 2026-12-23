import AppKit

/// A folder shown in the grid.
public struct FolderTile: Identifiable {
    public enum Target {
        /// Browsed through this source.
        case folder(any MediaSource)
        /// An encrypted vault inside a plain folder; opening it unlocks it.
        case vault(URL)
    }

    public let id = UUID()
    public let name: String
    public let target: Target
}

/// What a folder tile shows of the folder's contents. Held in memory only.
public struct FolderPreview {
    public var images: [NSImage] = []
    public var photos = 0
    public var videos = 0
    public var folders = 0
}
