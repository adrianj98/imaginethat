import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Renders the previews Go cannot: JPEGs of HEIC, camera RAW and video frames.
/// Bytes stay in memory; nothing here writes a file.
public enum ThumbDecoderAdapter {
    private static let jpegQuality = 0.8

    /// A JPEG preview, longest edge at most `maxEdge`, or nil if `data` cannot
    /// be decoded.
    public static func decodeImage(_ data: Data, ext: String, maxEdge: Int) -> Data? {
        var hint: [CFString: Any] = [:]
        if let type = UTType(filenameExtension: ext) {
            hint[kCGImageSourceTypeIdentifierHint] = type.identifier
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, hint as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return jpeg(of: image)
    }

    /// A JPEG of an early frame of the video open as Go file handle `file`, or
    /// nil if it cannot be decoded. Blocks while AVFoundation reads the file
    /// through the handle, so never call it on the main thread.
    public static func decodeVideo(file: Int64, ext: String, maxEdge: Int) -> Data? {
        let loader = EncryptedResourceLoader(bridge: BorrowedFileReader(file: file), relativePath: "video.\(ext)")
        var components = URLComponents()
        components.scheme = "imagethat-thumb"
        components.host = "file"
        components.path = "/video.\(ext)"
        guard let url = components.url else { return nil }

        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "com.imagethat.thumbloader"))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: maxEdge, height: maxEdge)
        generator.appliesPreferredTrackTransform = true

        // One second in avoids a black first frame; a shorter clip has no frame there.
        let image = frame(from: generator, atSeconds: 1) ?? frame(from: generator, atSeconds: 0)
        return withExtendedLifetime(loader) { image.flatMap(jpeg(of:)) }
    }

    private static func frame(from generator: AVAssetImageGenerator, atSeconds seconds: Double) -> CGImage? {
        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var frame: CGImage?
        generator.generateCGImageAsynchronously(for: CMTime(seconds: seconds, preferredTimescale: 600)) { image, _, _ in
            frame = image
            finished.signal()
        }
        finished.wait()
        return frame
    }

    private static func jpeg(of image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// A file Go lends for the length of one `decodeVideo` call. Go closes it.
private final class BorrowedFileReader: EncryptedRangeReading, @unchecked Sendable {
    private let file: Int64

    init(file: Int64) {
        self.file = file
    }

    func readRange(path: String, offset: Int64, length: Int32) throws -> Data {
        try SourceBridge.readAtBlocking(file: file, offset: offset, length: Int(length))
    }

    func fileSize(path: String) throws -> Int64 {
        try SourceBridge.fileSizeBlocking(file: file)
    }
}
