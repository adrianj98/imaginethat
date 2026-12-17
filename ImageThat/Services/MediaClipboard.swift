import AppKit
import AVFoundation
import CoreImage
import UniformTypeIdentifiers

/// Puts a photo, a video frame, or part of either on the clipboard.
public enum MediaClipboard {
    /// Clipboard-manager conventions (nspasteboard.org): don't show it, don't
    /// keep it in a history. Vault content is copied this way too.
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// `image`, cut to `fraction` (0...1, top-left origin) when given.
    public static func crop(_ image: CGImage, to fraction: CGRect?) -> CGImage? {
        guard let fraction else { return image }
        return image.cropping(to: ViewerSelection.pixelRect(fraction, width: image.width, height: image.height))
    }

    /// The picture as the viewer shows it. An NSImage's CGImage can come back
    /// unrotated for a photo with an EXIF orientation; then draw it upright.
    public static func upright(_ image: NSImage, cgImage: CGImage) -> CGImage? {
        let shownWide = image.size.width > image.size.height
        let pixelsWide = cgImage.width > cgImage.height
        guard shownWide != pixelsWide, image.size.width != image.size.height else { return cgImage }
        let w = cgImage.height, h = cgImage.width
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    /// For Edit > Copy: the same PNG and markers as `write`.
    public static func itemProvider(for image: CGImage) -> NSItemProvider? {
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return nil }
        let provider = NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)
        for marker in [concealedType, transientType] {
            provider.registerDataRepresentation(forTypeIdentifier: marker.rawValue, visibility: .all) { done in
                done(Data(), nil)
                return nil
            }
        }
        return provider
    }

    /// Writes `image` as PNG and TIFF, replacing what was there.
    @discardableResult
    public static func write(_ image: CGImage, to pasteboard: NSPasteboard = .general) -> Bool {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        pasteboard.clearContents()
        pasteboard.declareTypes([.png, .tiff, concealedType, transientType], owner: nil)
        var ok = pasteboard.setData(png, forType: .png)
        if let tiff = rep.tiffRepresentation { ok = pasteboard.setData(tiff, forType: .tiff) && ok }
        pasteboard.setData(Data(), forType: concealedType)
        pasteboard.setData(Data(), forType: transientType)
        return ok
    }
}

/// Hands the viewer the frame a video is showing. The video view registers
/// its player; the viewer asks for the frame when the user copies.
@MainActor
public final class VideoFrameGrabber: ObservableObject {
    public private(set) weak var player: AVPlayer?
    /// Display size of the video (rotation applied), once known.
    @Published public private(set) var displaySize: CGSize = .zero
    private var output: AVPlayerItemVideoOutput?
    private var orientation: CGImagePropertyOrientation = .up
    private var sizeTask: Task<Void, Never>?
    public let clock = VideoClock()
    private var timeObserver: Any?

    public init() {}

    public func attach(_ player: AVPlayer) {
        detach()
        self.player = player
        clock.player = player
        clock.time = 0
        clock.duration = 0
        clock.isPlaying = false
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self, weak player] time in
            guard let self, let player else { return }
            if let t = time.seconds.nonNaN, t != self.clock.time { self.clock.time = t }
            if let d = player.currentItem?.duration.seconds.nonNaN, d != self.clock.duration { self.clock.duration = d }
            let playing = player.rate != 0
            if playing != self.clock.isPlaying { self.clock.isPlaying = playing }
        }
        guard let item = player.currentItem else { return }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        item.add(output)
        self.output = output
        let asset = item.asset
        sizeTask = Task { [weak self] in
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform),
                  !Task.isCancelled else { return }
            let shown = natural.applying(transform)
            self?.displaySize = CGSize(width: abs(shown.width), height: abs(shown.height))
            self?.orientation = Self.orientation(of: transform)
        }
    }

    public func detach() {
        sizeTask?.cancel()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        clock.player = nil
        if let output, let item = player?.currentItem, item.outputs.contains(output) {
            item.remove(output)
        }
        output = nil
        player = nil
        displaySize = .zero
        orientation = .up
    }

    /// The frame on screen now, upright, at the video's own resolution.
    public func currentFrame() -> CGImage? {
        guard let player, let item = player.currentItem else { return nil }
        let time = item.currentTime()
        if let output, let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
            let image = CIImage(cvPixelBuffer: buffer).oriented(orientation)
            return CIContext(options: [.cacheIntermediates: false])
                .createCGImage(image, from: image.extent)
        }
        // No decoded frame handed to the output yet (e.g. paused before it
        // was attached): decode the one frame at this time.
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try? generator.copyCGImage(at: time, actualTime: nil)
    }

    public static func orientation(of t: CGAffineTransform) -> CGImagePropertyOrientation {
        switch (t.a.rounded(), t.b.rounded(), t.c.rounded(), t.d.rounded()) {
        case (0, 1, -1, 0): return .right
        case (0, -1, 1, 0): return .left
        case (-1, 0, 0, -1): return .down
        default: return .up
        }
    }
}
