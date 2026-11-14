import AppKit
import AVFoundation
import ImageThatCore

/// Copying a photo, a video frame, or a dragged-out part of either: mapping
/// the drag to pixels at any zoom, cutting the right pixels, and what lands
/// on the clipboard. Uses a private pasteboard, not the user's.
@MainActor
enum CopyTest {
    static func run(_ check: (String, Bool, String) -> Void) async {
        print("\n--- Copy to Clipboard ---")
        selection(check)
        cropping(check)
        pasteboard(check)
        await videoFrame(check)
    }

    static func selection(_ check: (String, Bool, String) -> Void) {
        let stage = CGSize(width: 800, height: 600)
        // A 2:1 picture on a 4:3 stage: letterboxed top and bottom.
        let fit = ViewerSelection.mediaRect(mediaSize: CGSize(width: 2000, height: 1000), stage: stage)
        check("fitted media is letterboxed", fit == CGRect(x: 0, y: 100, width: 800, height: 400), "\(fit)")

        let whole = ViewerSelection.fraction(of: CGRect(x: -50, y: 0, width: 1000, height: 600), mediaRect: fit)
        check("a drag past the picture covers all of it", whole == CGRect(x: 0, y: 0, width: 1, height: 1),
              "\(String(describing: whole))")
        check("a drag in the letterbox selects nothing",
              ViewerSelection.fraction(of: CGRect(x: 10, y: 10, width: 100, height: 50), mediaRect: fit) == nil, "")

        // Zoomed 2x and panned right by 100: the stage centre (400,300) shows
        // the point 100/1600 left of the picture's middle.
        let zoomed = ViewerSelection.mediaRect(mediaSize: CGSize(width: 2000, height: 1000), stage: stage,
                                               scale: 2, offset: CGSize(width: 100, height: 0))
        check("zoomed media rect", zoomed == CGRect(x: -300, y: -100, width: 1600, height: 800), "\(zoomed)")
        let f = ViewerSelection.fraction(of: CGRect(x: 380, y: 280, width: 40, height: 40), mediaRect: zoomed)
        let px = f.map { ViewerSelection.pixelRect($0, width: 2000, height: 1000) }
        check("zoomed selection maps to source pixels", px == CGRect(x: 850, y: 475, width: 50, height: 50),
              "\(String(describing: px))")

        let r = ViewerSelection.rect(from: CGPoint(x: 500, y: 50), to: CGPoint(x: 100, y: 900),
                                     within: CGRect(x: 0, y: 100, width: 800, height: 400))
        check("drag up-left is clamped and normalised", r == CGRect(x: 100, y: 100, width: 400, height: 400), "\(r)")

        let tiny = ViewerSelection.pixelRect(CGRect(x: 0.9999, y: 0.5, width: 0.00001, height: 0), width: 10, height: 10)
        check("a sliver is still one pixel inside the image", tiny == CGRect(x: 9, y: 5, width: 1, height: 1), "\(tiny)")
    }

    /// 200 × 100: left half red, right half blue, bottom-right quarter green.
    static func quadrants() -> CGImage {
        let ctx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // Core Graphics' origin is bottom left: y 0..<50 is the bottom half.
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1); ctx.fill(CGRect(x: 100, y: 50, width: 100, height: 50))
        ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1); ctx.fill(CGRect(x: 100, y: 0, width: 100, height: 50))
        return ctx.makeImage()!
    }

    static func colour(_ image: CGImage) -> NSColor? {
        NSBitmapImageRep(cgImage: image).colorAt(x: image.width / 2, y: image.height / 2)?
            .usingColorSpace(.sRGB)
    }

    static func cropping(_ check: (String, Bool, String) -> Void) {
        let image = quadrants()
        let whole = MediaClipboard.crop(image, to: nil)
        check("no selection copies the whole image", whole?.width == 200 && whole?.height == 100, "")

        let bottomRight = MediaClipboard.crop(image, to: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
        let c = bottomRight.flatMap(colour)
        check("selection cuts the pixels under it (top-left origin)",
              bottomRight?.width == 100 && bottomRight?.height == 50 && (c?.greenComponent ?? 0) > 0.9,
              "\(String(describing: c))")

        // A portrait photo whose pixels are stored landscape (EXIF rotation).
        let portrait = NSImage(size: NSSize(width: 100, height: 200))
        let upright = MediaClipboard.upright(portrait, cgImage: image)
        check("unrotated pixels are drawn upright", upright?.width == 100 && upright?.height == 200, "")
        let same = MediaClipboard.upright(NSImage(size: NSSize(width: 400, height: 200)), cgImage: image)
        check("upright pixels are used as they are", same === image, "")

        check("video rotation 90° reads as .right",
              VideoFrameGrabber.orientation(of: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)) == .right, "")
        check("no rotation reads as .up", VideoFrameGrabber.orientation(of: .identity) == .up, "")
    }

    static func pasteboard(_ check: (String, Bool, String) -> Void) {
        let board = NSPasteboard(name: NSPasteboard.Name("ai.alertd.imagethat.copytest"))
        defer { board.releaseGlobally() }
        board.setString("old", forType: .string)
        let crop = MediaClipboard.crop(quadrants(), to: CGRect(x: 0, y: 0, width: 0.5, height: 1))!
        let ok = MediaClipboard.write(crop, to: board)
        let types = board.types ?? []
        check("writes PNG and TIFF", ok && types.contains(.png) && types.contains(.tiff), "\(types)")
        check("replaces what was there", board.string(forType: .string) == nil, "")
        check("marked concealed and transient for clipboard managers",
              types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
                  && types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")), "\(types)")
        let pasted = board.data(forType: .png).flatMap { NSBitmapImageRep(data: $0) }
        let c = pasted?.cgImage.flatMap(colour)
        check("pastes back as the selected pixels",
              pasted?.pixelsWide == 100 && pasted?.pixelsHigh == 100 && (c?.redComponent ?? 0) > 0.9,
              "\(String(describing: pasted?.size)) \(String(describing: c))")

        let provider = MediaClipboard.itemProvider(for: crop)
        check("Edit > Copy offers PNG", provider?.hasItemConformingToTypeIdentifier("public.png") == true,
              "\(provider?.registeredTypeIdentifiers ?? [])")
    }

    static func videoFrame(_ check: (String, Bool, String) -> Void) async {
        guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            print("  SKIP: video frame (no ffmpeg)")
            return
        }
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("imagethat-copytest.mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try SlowVideoTest.exec(ffmpeg, ["-hide_banner", "-loglevel", "error", "-y",
                                            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=2",
                                            "-c:v", "libx264", "-pix_fmt", "yuv420p", url.path])
        } catch {
            check("make test video", false, "\(error)")
            return
        }
        let player = AVPlayer(url: url)
        let grabber = VideoFrameGrabber()
        grabber.attach(player)
        _ = await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
        for _ in 0..<50 where grabber.displaySize == .zero { try? await Task.sleep(for: .milliseconds(50)) }
        check("knows the video's size", grabber.displaySize == CGSize(width: 320, height: 180), "\(grabber.displaySize)")
        let frame = grabber.currentFrame()
        check("grabs the paused frame at full size", frame?.width == 320 && frame?.height == 180,
              "\(String(describing: frame.map { ($0.width, $0.height) }))")
        grabber.detach()
        check("detach forgets the player", grabber.player == nil && player.currentItem?.outputs.isEmpty == true, "")
    }
}
