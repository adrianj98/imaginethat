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
        var diag: [String: [(apple: Double, fit: Double)]] = [:]
        for file in files {
            guard let src = NSImage(contentsOfFile: "\(folder)/\(file)")?
                .cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            let original = CIImage(cgImage: src)
            guard let goal = AutoEnhance.stats(of: AutoEnhance.proxyImage(original)) else { continue }
            for spoil in spoils {
                let spoiled = spoil.apply(original).cropped(to: original.extent)
                guard let spoiledCG = context.createCGImage(spoiled, from: spoiled.extent) else { continue }
                let start = Date()
                let recipe = AutoEnhance.recipe(for: spoiledCG) ?? EditRecipe()
                let seconds = Date().timeIntervalSince(start)
                let fixed = ImageEditingPipeline.apply(recipe, to: CIImage(cgImage: spoiledCG))
                let before = AutoEnhance.stats(of: AutoEnhance.proxyImage(CIImage(cgImage: spoiledCG)))!.distance(to: goal)
                let after = AutoEnhance.stats(of: AutoEnhance.proxyImage(fixed))!.distance(to: goal)
                // Apart: how far macOS's own correction lands from the original,
                // and how closely the sliders reproduce macOS's correction.
                let spoiledProxy = AutoEnhance.proxyImage(CIImage(cgImage: spoiledCG))
                let apple = AutoEnhance.plan(for: spoiledProxy)?.goal
                let appleFromOriginal = apple.map { $0.distance(to: goal) } ?? before
                let fitError: Double
                if let apple {
                    let fitOnly = AutoEnhance.fit(spoiledProxy, to: apple)
                    fitError = AutoEnhance.stats(of: ImageEditingPipeline.apply(fitOnly, to: spoiledProxy))!.distance(to: apple)
                } else {
                    fitError = 0
                }
                diag[spoil.name, default: []].append((appleFromOriginal, fitError))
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
                let sp = AutoEnhance.stats(of: spoiledProxy)!
                let fx = AutoEnhance.stats(of: AutoEnhance.proxyImage(fixed))!
                let gl = AutoEnhance.plan(for: spoiledProxy)?.goal
                if ProcessInfo.processInfo.environment["AUTO_DEBUG"] != nil {
                    print(String(format: "  warmth orig %.3f spoiled %.3f goal %.3f result %.3f | tint orig %.3f spoiled %.3f goal %.3f result %.3f | mid orig %.3f spoiled %.3f goal %.3f result %.3f",
                                 goal.warmth, sp.warmth, gl?.warmth ?? Double.nan, fx.warmth, goal.tint, sp.tint, gl?.tint ?? Double.nan, fx.tint,
                                 goal.midtones, sp.midtones, gl?.midtones ?? Double.nan, fx.midtones))
                }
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
                let d = diag[spoil.name] ?? []
                let n = Double(max(d.count, 1))
                print(String(format: "%@: %d good, %d bad, of %d, %.2f s; macOS's correction from original %.4f, sliders' miss of macOS %.4f",
                             spoil.name, t.better, t.worse, t.total, t.seconds / Double(max(t.total, 1)),
                             d.map(\.apple).reduce(0, +) / n, d.map(\.fit).reduce(0, +) / n))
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
}
