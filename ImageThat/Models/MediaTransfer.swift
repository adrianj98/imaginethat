import Foundation
import UniformTypeIdentifiers
import CoreTransferable

public struct MediaTransfer: Transferable, Codable, Sendable {
    /// The Go source the item is in, an unlocked vault's included.
    public let sourceID: String
    /// The item's path in that source.
    public let path: String

    public init(sourceID: String, path: String) {
        self.sourceID = sourceID
        self.path = path
    }

    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .imageThatTransfer)
    }
}

extension MediaTransfer {
    /// Create a MediaTransfer for dragging a media item from its current source
    public init?(for item: MediaItem, source: (any MediaSource)?) {
        guard let go = source as? GoSource else { return nil }
        self.init(sourceID: go.sourceID, path: go.path(of: item))
    }
}

extension UTType {
    public static let imageThatTransfer = UTType(exportedAs: "com.adrianm.imagethat.transfer")
}
