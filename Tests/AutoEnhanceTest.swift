import Foundation
import AppKit
import CoreGraphics
import CoreImage
import ImageThatCore

/// The Auto button and the live preview, through the Go engine.
enum AutoEnhanceTest {
    static func run(_ check: (String, Bool, String) -> Void) async {
        print("\n--- Auto and preview ---")
        guard let photo = scene() else { check("make a test photo", false, ""); return }

        let dim = darkAndBlue(photo)
        var current = EditRecipe()
        current.rotation = 90; current.look = "builtin:warm"; current.vignette = 0.4; current.warmth = 0.5
        current.crop = CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)
        guard let auto = EditPixels(dim)?.auto(current) else {
            check("Auto suggests a correction for a dark photo", false, ""); return
        }
        check("Auto leaves rotation, crop, look and vignette alone",
              auto.rotation == 90 && auto.look == "builtin:warm" && auto.vignette == 0.4
                && abs((auto.crop?.width ?? 0) - 0.5) < 0.0001, "\(auto)")
        check("Auto brightens a dark photo", auto.exposure > 0.3, "\(auto)")
        check("Auto leaves colour casts alone", auto.warmth == 0 && auto.tint == 0, "\(auto)")
        let bright = CIImage(cgImage: photo).applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 1.0])
        if let cg = CIContext().createCGImage(bright, from: bright.extent) {
            let lifted = EditPixels(cg)?.auto() ?? EditRecipe()
            check("Auto doesn't brighten an already bright photo", lifted.exposure <= 0, "\(lifted)")
        }

        // See-through pixels survive, colours and all.
        let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 1, green: 0.5, blue: 0, alpha: 0.5)
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let glass = EditPixels(ctx.makeImage()!)?.render(EditRecipe())
        let colour = glass.flatMap { NSBitmapImageRep(cgImage: $0).colorAt(x: 1, y: 1) }
        check("transparency is kept", colour.map { abs($0.alphaComponent - 0.5) < 0.01 && abs($0.redComponent - 1) < 0.02
            && abs($0.greenComponent - 0.5) < 0.02 } ?? false, "\(String(describing: colour))")

        await preview(check)
    }

    @MainActor
    static func preview(_ check: (String, Bool, String) -> Void) async {
        let big = EditRecipeTest.solid(width: 3000, height: 1500, r: 0.5, g: 0.5, b: 0.5)!
        let preview = EditPreview()
        var shown: [NSImage] = []
        for i in 1...50 {
            var r = EditRecipe()
            r.exposure = Float(i) / 50
            preview.show(r, of: big, includeCrop: true) { shown.append($0) }
            try? await Task.sleep(for: .milliseconds(2))
        }
        func wide(_ image: NSImage) -> Int { image.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width ?? 0 }
        for _ in 0..<100 where !(shown.last.map { wide($0) == 3000 } ?? false) { try? await Task.sleep(for: .milliseconds(100)) }
        check("the preview ends at full size", shown.last.map { wide($0) } == 3000, "\(shown.map { wide($0) })")
        check("every preview has the photo's own size", shown.allSatisfy { $0.size == NSSize(width: 3000, height: 1500) }, "")
        let last = shown.last?.cgImage(forProposedRect: nil, context: nil, hints: nil).map { EditRecipeTest.luma($0) } ?? 0
        check("the preview ends on the newest setting", abs(last - 0.686) < 0.02, "\(last)")

        shown = []
        preview.show(EditRecipe(), of: big, includeCrop: true) { shown.append($0) }
        preview.stop()
        try? await Task.sleep(for: .milliseconds(800))
        check("nothing is shown after editing stops", shown.isEmpty, "")
    }

    /// A photo-like test image: a sky-to-ground gradient with coloured shapes.
    static func scene() -> CGImage? {
        let w = 480, h = 320
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let colors = [CGColor(red: 0.45, green: 0.6, blue: 0.85, alpha: 1),
                      CGColor(red: 0.85, green: 0.8, blue: 0.7, alpha: 1),
                      CGColor(red: 0.3, green: 0.45, blue: 0.2, alpha: 1)] as CFArray
        let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.55, 1])!
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(h)), end: .zero, options: [])
        let shapes: [(CGRect, (CGFloat, CGFloat, CGFloat))] = [
            (CGRect(x: 40, y: 40, width: 120, height: 90), (0.8, 0.2, 0.15)),
            (CGRect(x: 200, y: 60, width: 80, height: 140), (0.95, 0.85, 0.3)),
            (CGRect(x: 320, y: 30, width: 110, height: 70), (0.1, 0.1, 0.12)),
            (CGRect(x: 330, y: 200, width: 60, height: 60), (0.98, 0.98, 0.96)),
        ]
        for (rect, c) in shapes {
            ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
            ctx.fillEllipse(in: rect)
        }
        return ctx.makeImage()
    }

    /// The scene underexposed by about four stops with a blue cast.
    static func darkAndBlue(_ image: CGImage) -> CGImage {
        let out = CIImage(cgImage: image).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.06, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0.07, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0.10, w: 0),
        ])
        return CIContext().createCGImage(out, from: out.extent)!
    }
}
