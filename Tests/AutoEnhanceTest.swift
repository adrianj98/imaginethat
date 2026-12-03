import Foundation
import CoreGraphics
import CoreImage
import ImageThatCore

/// The Auto button: macOS's correction, turned into slider values.
enum AutoEnhanceTest {
    static func run(_ check: (String, Bool, String) -> Void) {
        print("\n--- Auto ---")
        guard let photo = scene() else { check("make a test photo", false, ""); return }

        // The search alone: a known edit is found again from its result.
        let proxy = AutoEnhance.proxyImage(CIImage(cgImage: photo))
        var known = EditRecipe()
        known.exposure = 0.6; known.warmth = 0.4; known.shadows = 0.2
        if let goal = AutoEnhance.stats(of: ImageEditingPipeline.apply(known, to: proxy)),
           let start = AutoEnhance.stats(of: proxy),
           let found = AutoEnhance.stats(of: ImageEditingPipeline.apply(AutoEnhance.fit(proxy, to: goal), to: proxy)) {
            let before = gap(start, goal), after = gap(found, goal)
            check("the slider search matches a known edit", after < before * 0.1, "gap \(before) → \(after)")
        } else {
            check("measure the test photo", false, "")
        }

        // Auto on a dark photo with a blue cast.
        let dim = darkAndBlue(photo)
        var current = EditRecipe()
        current.rotation = 90; current.look = "builtin:warm"; current.vignette = 0.4
        current.crop = CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)
        let started = Date()
        guard let auto = AutoEnhance.recipe(for: dim, current: current) else {
            check("Auto suggests a correction for a dark, blue photo", false, "macOS suggested nothing")
            return
        }
        let seconds = Date().timeIntervalSince(started)
        check("Auto takes under two seconds", seconds < 2, String(format: "%.2f s", seconds))
        check("Auto leaves rotation, crop, look and vignette alone",
              auto.rotation == 90 && auto.look == "builtin:warm" && auto.vignette == 0.4 && auto.crop == current.crop, "\(auto)")

        var tone = auto
        tone.rotation = 0; tone.crop = nil; tone.look = nil; tone.vignette = 0
        let original = AutoEnhance.stats(of: CIImage(cgImage: dim))!
        let corrected = AutoEnhance.stats(of: ImageEditingPipeline.apply(tone, to: CIImage(cgImage: dim)))!
        check("Auto brightens a dark photo", corrected.midtones > original.midtones + 0.03,
              "midtones \(original.midtones) → \(corrected.midtones); \(tone)")
        // Without a face macOS doesn't balance colour, and guessing a cast made
        // more Kodak photos worse than better, so Auto leaves colour alone.
        check("Auto leaves colour alone without a face", tone.warmth == 0 && tone.tint == 0, "\(tone)")
        check("Auto leaves brightness and saturation neutral",
              tone.brightness == 0 && tone.saturation == 1, "\(tone)")

        // On a photo that is already bright, Auto doesn't brighten it further.
        let bright = CIImage(cgImage: photo).applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 1.0])
        if let brightCG = CIContext().createCGImage(bright, from: bright.extent),
           let lifted = AutoEnhance.recipe(for: brightCG) {
            check("Auto doesn't brighten an already bright photo", lifted.exposure <= 0 && lifted.highlights <= 0, "\(lifted)")
        }
        check("Auto's values are whole slider points",
              [tone.exposure, tone.shadows, tone.highlights, tone.warmth, tone.tint, tone.vibrance]
                .allSatisfy { abs($0 * 100 - ($0 * 100).rounded()) < 0.001 }, "\(tone)")
    }

    static func gap(_ a: AutoEnhance.Stats, _ b: AutoEnhance.Stats) -> Double {
        abs(a.shadows - b.shadows) + abs(a.midtones - b.midtones) + abs(a.highlights - b.highlights)
            + abs(a.warmth - b.warmth) + abs(a.tint - b.tint) + abs(a.colorfulness - b.colorfulness)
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

    /// The scene underexposed by about two stops with a blue cast.
    static func darkAndBlue(_ image: CGImage) -> CGImage {
        let out = CIImage(cgImage: image).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.22, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0.26, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0.36, w: 0),
        ])
        return CIContext().createCGImage(out, from: out.extent)!
    }
}
