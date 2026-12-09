import AppKit
import CoreGraphics
import Foundation
import ImageThatCore
import SwiftUI

/// AI photo edits: the sizes the model works at, pixels in and out, the list
/// of optional models, and, when asked for, a real edit with the real model.
enum AIEditTest {
    static func run(_ check: (String, Bool, String) -> Void) async {
        print("\n--- AI Edits ---")
        sizes(check)
        pixels(check)
        await models(check)
    }

    static func sizes(_ check: (String, Bool, String) -> Void) {
        let big = AIEditor.workingSize(for: CGSize(width: 6000, height: 4000), maxPixels: 1_000_000)
        check("a large photo is worked on at about a megapixel",
              big.width % 16 == 0 && big.height % 16 == 0 && big.width * big.height <= 1_050_000
                  && big.width * big.height >= 900_000, "got \(big)")
        check("it keeps the photo's shape", abs(Double(big.width) / Double(big.height) - 1.5) < 0.03, "got \(big)")
        let small = AIEditor.workingSize(for: CGSize(width: 512, height: 768), maxPixels: 1_000_000)
        check("a small photo is not enlarged", small == (512, 768), "got \(small)")
        let odd = AIEditor.workingSize(for: CGSize(width: 700, height: 333), maxPixels: 1_000_000)
        check("sides are rounded to multiples of 16", odd.width % 16 == 0 && odd.height % 16 == 0
                  && abs(odd.width - 700) <= 8 && abs(odd.height - 333) <= 8, "got \(odd)")
        let tiny = AIEditor.workingSize(for: CGSize(width: 5, height: 3), maxPixels: 1_000_000)
        check("a tiny photo still has a size", tiny == (16, 16), "got \(tiny)")
        let result = AIEditor.resultSize(for: CGSize(width: 700, height: 333), maxPixels: 1_000_000)
        check("the result has the photo's exact shape", result == (700, 333), "got \(result)")
        let draft = AIEditor.resultSize(for: CGSize(width: 6000, height: 4000), maxPixels: AIEditor.Quality.draft.rawValue == "Draft" ? 500_000 : 0)
        check("a draft is about half a megapixel", draft.width * draft.height <= 510_000 && draft.width * draft.height >= 490_000,
              "got \(draft)")
    }

    static func pixels(_ check: (String, Bool, String) -> Void) {
        // Red above green, so a flipped image shows.
        let width = 32, height = 16
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
        let image = ctx.makeImage()!

        guard let rgb = AIEditor.rgb(of: image, width: width, height: height) else {
            check("a photo becomes RGB bytes", false, "nil")
            return
        }
        check("RGB bytes have no padding", rgb.count == width * height * 3, "\(rgb.count)")
        let top = (rgb[0], rgb[1], rgb[2]), bottomStart = (height - 1) * width * 3
        let bottom = (rgb[bottomStart], rgb[bottomStart + 1], rgb[bottomStart + 2])
        check("the first row is the top of the photo", top.0 > 200 && top.1 < 50 && bottom.1 > 200 && bottom.0 < 50,
              "top \(top) bottom \(bottom)")

        let back = rgb.withUnsafeBufferPointer { AIEditor.image(rgb: $0.baseAddress!, width: width, height: height, drawnAt: width, height) }
        guard let back else {
            check("RGB bytes become a picture", false, "nil")
            return
        }
        let t = EditRecipeTest.pixel(back, x: 3, y: 2), b = EditRecipeTest.pixel(back, x: 3, y: height - 3)
        check("the picture comes back the right way up", t.r > 0.8 && t.g < 0.2 && b.g > 0.8 && b.r < 0.2, "top \(t) bottom \(b)")
        let scaled = rgb.withUnsafeBufferPointer { AIEditor.image(rgb: $0.baseAddress!, width: width, height: height, drawnAt: 30, 15) }
        check("the result is drawn at the size asked for", scaled?.width == 30 && scaled?.height == 15, "")
    }

    @MainActor
    static func models(_ check: (String, Bool, String) -> Void) async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("imagethat-ai-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AIModelStore(directory: dir)
        let model = store.model(AIEditor.modelID)
        check("the editing model is listed", model != nil, "models: \(store.models.map(\.id))")
        check("it says what the consent card needs", model.map {
            !$0.does.isEmpty && !$0.license.isEmpty && $0.licenseURL.hasPrefix("https://") && !$0.source.isEmpty && $0.bytes > 1 << 30
        } ?? false, "\(String(describing: model))")
        check("nothing is installed or on disk before a download", model?.installed == false && model?.onDisk == 0, "")
        check("listing the models fetched nothing",
              ((try? FileManager.default.subpathsOfDirectory(atPath: dir.path)) ?? ["?"]).isEmpty, "")
        check("no download is running unless asked for", store.download == nil, "")
        check("a model that isn't installed has no path", store.path(of: AIEditor.modelID, role: "diffusion") == nil, "")

        check("a finished or cancelled download says nothing",
              AIModelStore.message(for: 0) == nil && AIModelStore.message(for: -7) == nil, "")
        check("a full disk is named", AIModelStore.message(for: -20)?.contains("disk space") == true, "")
        check("a bad download is named", AIModelStore.message(for: -21)?.contains("deleted") == true, "")

        // Without the model, an edit is refused before anything is loaded.
        let photo = EditRecipeTest.solid(width: 64, height: 64, r: 0.2, g: 0.4, b: 0.8)!
        var refusal: AIEditError?
        do {
            _ = try await AIEditor.shared.edit(photo, instruction: "make it red", models: store)
        } catch let error as AIEditError {
            refusal = error
        } catch {}
        let expected: [AIEditError] = !AIEditor.isIncluded ? [.libraryMissing]
            : !AIEditor.hasEnoughMemory ? [.notEnoughMemory] : [.modelMissing]
        check("an edit without the model is refused", refusal.map(expected.contains) ?? false, "got \(String(describing: refusal))")
    }

    /// `IntegrationTest ai-edit <models dir> <photo> <output png>`: one real
    /// edit with the installed model, then a cancelled one. Slow (minutes).
    static func real(modelsDir: String, photo: String, output: String, _ check: (String, Bool, String) -> Void) async {
        print("\n--- AI Edit, real model ---")
        check("this build includes the editing library", AIEditor.isIncluded, "no libstable-diffusion.dylib found")
        let store = await AIModelStore(directory: URL(fileURLWithPath: modelsDir))
        let installed = await store.model(AIEditor.modelID)?.installed == true
        check("the model is installed in \(modelsDir)", installed, "")
        guard AIEditor.isIncluded, installed, let image = NSImage(contentsOfFile: photo)?
            .cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            check("the photo opens", false, photo)
            return
        }

        let temp = NSTemporaryDirectory()
        let before = Set((try? FileManager.default.subpathsOfDirectory(atPath: temp)) ?? [])
        let modelFiles = Set((try? FileManager.default.subpathsOfDirectory(atPath: modelsDir)) ?? [])

        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var stages: [AIEditor.Progress] = []
            func add(_ p: AIEditor.Progress) { lock.lock(); stages.append(p); lock.unlock() }
        }
        let seen = Seen()
        let started = Date()
        do {
            let edited = try await AIEditor.shared.edit(image, instruction: "make the sky a pink sunset sky",
                                                        quality: .draft, seed: 42, models: store) { seen.add($0) }
            let took = Date().timeIntervalSince(started)
            print(String(format: "  edit took %.0f s", took))
            let want = AIEditor.resultSize(for: CGSize(width: image.width, height: image.height), maxPixels: 500_000)
            check("the result is the size promised", edited.width == want.width && edited.height == want.height,
                  "\(edited.width)x\(edited.height), want \(want)")
            // The top of the test photo is sky: it should have turned pink
            // (more red than blue), and the picture should not be blank.
            let sky = EditRecipeTest.pixel(edited, x: edited.width / 5, y: edited.height / 12)
            let was = EditRecipeTest.pixel(image, x: image.width / 5, y: image.height / 12)
            check("the sky changed towards pink", sky.r > sky.b && sky.r - sky.g > 0.1 && sky.r - sky.g > was.r - was.g + 0.1,
                  "was \(was), now \(sky)")
            let ground = EditRecipeTest.pixel(edited, x: edited.width / 2, y: edited.height - 20)
            let groundWas = EditRecipeTest.pixel(image, x: image.width / 2, y: image.height - 20)
            check("the ground was left much as it was",
                  abs(ground.r - groundWas.r) < 0.25 && abs(ground.g - groundWas.g) < 0.25 && abs(ground.b - groundWas.b) < 0.25,
                  "was \(groundWas), now \(ground)")
            check("progress was reported through the steps",
                  seen.stages.contains { $0.stage == .loading } && seen.stages.contains { $0.stage == .editing && $0.steps == 4 },
                  "\(seen.stages.map(\.label))")
            try? EditRecipeTest.pngData(edited).write(to: URL(fileURLWithPath: output))
        } catch {
            check("the edit runs", false, "\(error)")
        }

        // Cancelling stops it early and says so.
        let cancelStart = Date()
        let task = Task { try await AIEditor.shared.edit(image, instruction: "make it snow", quality: .draft, models: store) }
        try? await Task.sleep(for: .seconds(3))
        AIEditor.shared.cancel()
        var outcome = "finished"
        do { _ = try await task.value } catch AIEditError.cancelled { outcome = "cancelled" } catch { outcome = "\(error)" }
        check("a cancelled edit stops and says so", outcome == "cancelled", outcome)
        print(String(format: "  cancel took %.0f s", Date().timeIntervalSince(cancelStart)))

        // The photo must not have reached the disk.
        let after = Set((try? FileManager.default.subpathsOfDirectory(atPath: temp)) ?? [])
        let added = after.subtracting(before).filter { !$0.contains("imagethat-ai-") }
        check("the edit wrote nothing to the temp folder", added.isEmpty, "\(added.sorted().prefix(5))")
        check("the edit wrote nothing beside the model",
              Set((try? FileManager.default.subpathsOfDirectory(atPath: modelsDir)) ?? []) == modelFiles, "")
        AIEditor.shared.unloadNow()
    }

    /// `IntegrationTest ai-ui <installed models dir> <output folder>`: saves
    /// pictures of the AI panel before and after the model is downloaded, and
    /// of the Settings tab, for a person to look at.
    @MainActor
    static func renders(modelsDir: String, output: String) {
        _ = NSApplication.shared
        let out = URL(fileURLWithPath: output)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("imagethat-ai-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }

        func save(_ view: AnyView, _ name: String, dark: Bool) {
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = CGRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name + ".png"))
            print("  saved \(name).png \(Int(host.bounds.width))x\(Int(host.bounds.height))")
        }
        save(AIEditPreview.panel(models: AIModelStore(directory: empty)), "ai-consent", dark: true)
        let installed = AIModelStore(directory: URL(fileURLWithPath: modelsDir))
        save(AIEditPreview.panel(models: installed, instruction: "make the sky a pink sunset"), "ai-ready", dark: true)
        save(AIEditPreview.panel(models: installed, instruction: "make the sky a pink sunset", hasResult: true), "ai-result", dark: true)
        save(AIEditPreview.settings(), "ai-settings", dark: false)
    }
}
