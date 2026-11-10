import Foundation

public enum MediaType: Equatable {
    case image
    case video
}

public struct MediaItem: Identifiable, Hashable {
    public let id: UUID
    public let name: String
    public let url: URL
    public let mediaType: MediaType
    public let fileExtension: String
    /// The MIME type to play it as, from a source that knows one.
    public let contentType: String?

    public init(id: UUID = UUID(), name: String, url: URL, mediaType: MediaType, contentType: String? = nil) {
        self.id = id
        self.name = name
        self.url = url
        self.mediaType = mediaType
        self.fileExtension = url.pathExtension.lowercased()
        self.contentType = contentType
    }
}
