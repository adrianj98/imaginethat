import Foundation
import AppKit
import CoreImage
import ImageThatCore

/// `IntegrationTest auto-report <photos folder> <output folder>`: runs Auto on
/// real photos and on spoiled copies of them (too dark, too bright, blue,
/// orange), says whether Auto brought each copy back towards the original, and
/// writes side-by-side "spoiled | Auto | original" JPEGs to look at.
enum AutoReport {
    struct Spoil {
        let name: String
        let apply: (CIImage) -> CIImage
    }

    static let spoils: [Spoil] = [
        Spoil(name: "as-is") { $0 },
        Spoil(name: "dark") { $0.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -1.3]) },
        Spoil(name: "bright") { $0.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 1.0]) },
        Spoil(name: "blue") { matrix($0, r: 0.82, g: 0.93, b: 1.12) },
        Spoil(name: "orange") { matrix($0, r: 1.12, g: 0.97, b: 0.78) },
    ]

    static func matrix(_ image: CIImage, r: CGFloat, g: CGFloat, b: CGFloat) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: r, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0),
        ])
    }

    static let context = CIContext()

    static func run(folder: String, output: String) {
        let out = URL(fileURLWithPath: output)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { ["png", "jpg", "jpeg", "heic"].contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted()
        print("photo,spoil,seconds,before,after,verdict,exposure,shadows,highlights,warmth,tint,vibrance")
        var tally: [String: (better: Int, worse: Int, total: Int, seconds: Double)] = [:]
        for file in files {
            guard let src = NSImage(contentsOfFile: "\(folder)/\(file)")?
                .cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            let original = CIImage(cgImage: src)
            guard let goal = stats(of: proxyImage(original)) else { continue }
            for spoil in spoils {
                let spoiled = spoil.apply(original).cropped(to: original.extent)
                guard let spoiledCG = context.createCGImage(spoiled, from: spoiled.extent) else { continue }
                let start = Date()
                let recipe = EditPixels(spoiledCG, maxSide: 512)?.auto() ?? EditRecipe()
                let seconds = Date().timeIntervalSince(start)
                guard let fixedCG = ImageEditingPipeline.render(recipe, source: spoiledCG) else { continue }
                let fixed = CIImage(cgImage: fixedCG)
                let before = stats(of: proxyImage(CIImage(cgImage: spoiledCG)))!.distance(to: goal)
                let after = stats(of: proxyImage(fixed))!.distance(to: goal)
                // A good photo should barely move; a spoiled one should come back.
                let verdict: String
                if spoil.name == "as-is" {
                    verdict = after < 0.01 ? "kept" : (after < 0.03 ? "changed" : "CHANGED A LOT")
                } else {
                    verdict = after < before * 0.7 ? "better" : (after > before * 1.1 ? "WORSE" : "same")
                }
                var t = tally[spoil.name] ?? (0, 0, 0, 0)
                t.total += 1; t.seconds += seconds
                if verdict == "better" || verdict == "kept" { t.better += 1 }
                if verdict == "WORSE" || verdict == "CHANGED A LOT" { t.worse += 1 }
                tally[spoil.name] = t
                print(String(format: "%@,%@,%.2f,%.4f,%.4f,%@,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f",
                             file, spoil.name, seconds, before, after, verdict,
                             recipe.exposure, recipe.shadows, recipe.highlights, recipe.warmth, recipe.tint, recipe.vibrance))
                writeSheet([CIImage(cgImage: spoiledCG), fixed, original],
                           to: out.appendingPathComponent("\((file as NSString).deletingPathExtension)-\(spoil.name).jpg"))
            }
        }
        print("\nsummary: spoil, good (better/kept), bad (worse/changed a lot), photos, mean seconds")
        for spoil in spoils {
            if let t = tally[spoil.name] {
                print(String(format: "%@: %d good, %d bad, of %d, %.2f s",
                             spoil.name, t.better, t.worse, t.total, t.seconds / Double(max(t.total, 1))))
            }
        }
    }

    /// The images side by side, each 384 px wide.
    static func writeSheet(_ images: [CIImage], to url: URL) {
        var x: CGFloat = 0
        var sheet = CIImage.empty()
        for image in images {
            let scale = 384 / image.extent.width
            let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let placed = small.transformed(by: CGAffineTransform(translationX: x - small.extent.minX, y: -small.extent.minY))
            sheet = placed.composited(over: sheet)
            x += 384 + 8
        }
        guard let cg = context.createCGImage(sheet, from: sheet.extent) else { return }
        try? NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.85])?.write(to: url)
    }

    // MARK: - Measuring

    /// The photo's brightness spread and colour, measured on a small copy.
    struct Stats: Equatable, Sendable {
        var blacks: Double      // 2nd percentile luminance
        var shadows: Double     // 10th percentile luminance
        var midtones: Double    // median luminance
        var highlights: Double  // 90th percentile luminance
        var whites: Double      // 98th percentile luminance
        // A cast is a ratio: brightening a photo makes the same cast bigger in
        // absolute terms, so both are relative to the mean luminance.
        var warmth: Double      // mean red minus blue, over mean luminance
        var tint: Double        // mean green minus mean of red and blue, over mean luminance
        var colorfulness: Double // mean of max minus min channel

        func toneDistance(to o: Stats) -> Double {
            pow(blacks - o.blacks, 2) + pow(shadows - o.shadows, 2) + pow(midtones - o.midtones, 2)
                + pow(highlights - o.highlights, 2) + pow(whites - o.whites, 2)
        }

        func colorDistance(to o: Stats) -> Double {
            pow(warmth - o.warmth, 2) + pow(tint - o.tint, 2)
        }

        /// How far apart two photos look overall.
        func distance(to o: Stats) -> Double {
            toneDistance(to: o) + 0.5 * colorDistance(to: o) + pow(colorfulness - o.colorfulness, 2)
        }
    }

    static let proxySide: CGFloat = 128
    private static let statsContext = CIContext(options: [.cacheIntermediates: false])

    static func proxyImage(_ image: CIImage) -> CIImage {
        let side = max(image.extent.width, image.extent.height)
        guard side > proxySide else { return image }
        let scale = proxySide / side
        let scaled = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale])
        // Move to the origin so every render of the copy reads the same pixels.
        let moved = scaled.transformed(by: CGAffineTransform(translationX: -scaled.extent.minX, y: -scaled.extent.minY))
        return moved.cropped(to: CGRect(x: 0, y: 0, width: moved.extent.width.rounded(.down),
                                        height: moved.extent.height.rounded(.down)))
    }

    static func stats(of image: CIImage) -> Stats? {
        let extent = image.extent.integral
        let w = Int(extent.width), h = Int(extent.height)
        guard w > 0, h > 0, w * h <= 1 << 20 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        statsContext.render(image, toBitmap: &px, rowBytes: w * 4, bounds: extent, format: .RGBA8,
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var lumas = [Double]()
        lumas.reserveCapacity(w * h)
        var warm = 0.0, tint = 0.0, colorful = 0.0, lumaSum = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            let r = Double(px[i]) / 255, g = Double(px[i + 1]) / 255, b = Double(px[i + 2]) / 255
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            lumas.append(y)
            lumaSum += y
            warm += r - b
            tint += g - (r + b) / 2
            colorful += max(r, g, b) - min(r, g, b)
        }
        lumas.sort()
        let n = Double(lumas.count)
        let meanLuma = max(lumaSum / n, 0.02)
        func pct(_ p: Double) -> Double { lumas[min(lumas.count - 1, Int(p * n))] }
        return Stats(blacks: pct(0.02), shadows: pct(0.1), midtones: pct(0.5), highlights: pct(0.9), whites: pct(0.98),
                     warmth: warm / n / meanLuma, tint: tint / n / meanLuma, colorfulness: colorful / n)
    }
}
