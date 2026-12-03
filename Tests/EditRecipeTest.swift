import Foundation
import AppKit
import CoreGraphics
import ImageThatCore

/// Edit recipes: the saved format, .cube looks, what each setting does to the
/// pixels, and keeping the recipe beside the photo in a folder and a vault.
enum EditRecipeTest {
    static func run(_ check: (String, Bool, String) -> Void) async {
        print("\n--- Edit Recipes ---")
        format(check)
        cubes(check)
        rendering(check)
        await folderSidecars(check)
        await vaultSidecars(check)
    }

    // MARK: - Format

    static func format(_ check: (String, Bool, String) -> Void) {
        check("a new recipe changes nothing", EditRecipe().isIdentity, "")
        var r = EditRecipe()
        r.lookAmount = 0.3
        check("an amount without a look changes nothing", r.isIdentity, "")
        r.look = "builtin:mono"
        check("a look is an edit", !r.isIdentity, "")

        r.exposure = 0.7; r.warmth = -0.25; r.rotation = 90
        r.crop = CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.6)
        let back = (try? r.encoded()).flatMap { try? EditRecipe.decode($0) }
        check("a recipe survives saving and reading", back == r, "got \(String(describing: back))")

        let sparse = try? EditRecipe.decode(Data(#"{"version":1,"contrast":1.2,"futureKey":true}"#.utf8))
        check("missing keys take defaults and unknown keys are ignored",
              sparse?.contrast == 1.2 && sparse?.saturation == 1 && sparse?.look == nil, "got \(String(describing: sparse))")

        check("the sidecar is a hidden file beside the photo", EditRecipe.sidecarName(for: "a b.jpg") == ".a b.jpg.edit.json", "")
        check("the sidecar path keeps the folder",
              EditRecipe.sidecarPath(for: "trip/day 1/a.jpg") == "trip/day 1/.a.jpg.edit.json"
                  && EditRecipe.sidecarPath(for: "a.jpg") == ".a.jpg.edit.json",
              EditRecipe.sidecarPath(for: "trip/day 1/a.jpg"))
    }

    // MARK: - .cube files

    static func cubes(_ check: (String, Bool, String) -> Void) {
        let identity2 = """
        # a comment
        TITLE "Two"
        LUT_3D_SIZE 2
        DOMAIN_MIN 0 0 0
        DOMAIN_MAX 1.0 1 1
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
        if let parsed = try? CubeFile.parse(identity2) {
            let floats = parsed.cube.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            check("a .cube file parses with its title", parsed.title == "Two" && parsed.cube.dimension == 2, "\(parsed)")
            check("entries are RGBA with red changing fastest",
                  floats.count == 32 && Array(floats[4..<8]) == [1, 0, 0, 1] && Array(floats[16..<20]) == [0, 0, 1, 1],
                  "\(floats)")
        } else {
            check("a .cube file parses", false, "threw")
        }

        func fails(_ text: String, _ want: CubeFileError) -> Bool {
            do { _ = try CubeFile.parse(text); return false } catch { return (error as? CubeFileError) == want }
        }
        check("a file without a size is refused", fails("0 0 0\n", .missingSize), "")
        check("too few colours are refused", fails("LUT_3D_SIZE 2\n0 0 0\n", .wrongCount(expected: 8, found: 1)), "")
        check("a 1D LUT is refused", fails("LUT_1D_SIZE 16\n", .unsupported("A 1D LUT")), "")
        check("another input range is refused",
              fails("LUT_3D_SIZE 2\nDOMAIN_MAX 2 2 2\n", .unsupported("An input range other than 0 to 1")), "")
        check("a broken line is refused", fails("LUT_3D_SIZE 2\n0 0\n", .badLine(2)), "")

        // A user's folder: one good file, one bad one.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("imagethat-looks-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try? identity2.write(to: dir.appendingPathComponent("two.cube"), atomically: true, encoding: .utf8)
        try? "nonsense".write(to: dir.appendingPathComponent("bad.cube"), atomically: true, encoding: .utf8)
        try? "ignored".write(to: dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let library = LookLibrary(folder: dir)
        check("a .cube file in the folder becomes a look",
              library.look(id: "file:two.cube")?.name == "Two" && library.looks.count == LookLibrary.builtIn.count + 1,
              "\(library.looks.map(\.id))")
        check("a broken file is reported, not offered", library.problems.count == 1 && library.problems[0].hasPrefix("bad.cube"),
              "\(library.problems)")
    }

    // MARK: - What the settings do

    static func rendering(_ check: (String, Bool, String) -> Void) {
        guard let gray = solid(width: 40, height: 20, r: 0.5, g: 0.5, b: 0.5),
              let orange = solid(width: 40, height: 20, r: 0.9, g: 0.5, b: 0.2) else {
            check("make test images", false, ""); return
        }
        let base = centre(gray)

        var r = EditRecipe()
        r.exposure = 1
        check("exposure brightens", luma(render(r, gray)) > luma(base) + 0.1, "\(centre(render(r, gray)))")

        r = EditRecipe(); r.warmth = 0.8
        let warm = centre(render(r, gray))
        check("warmth makes grey warmer", warm.r > warm.b + 0.05, "\(warm)")
        r.warmth = -0.8
        let cool = centre(render(r, gray))
        check("negative warmth makes grey cooler", cool.b > cool.r + 0.05, "\(cool)")

        r = EditRecipe(); r.look = "builtin:mono"
        let mono = centre(render(r, orange))
        check("the Mono look removes colour", abs(mono.r - mono.b) < 0.02 && abs(mono.r - mono.g) < 0.02, "\(mono)")
        r.lookAmount = 0.5
        let half = centre(render(r, orange))
        check("a half-strength look keeps some colour", half.r - half.b > 0.2 && half.r - half.b < 0.6, "\(half)")
        r.look = "file:not-installed.cube"; r.lookAmount = 1
        let missing = centre(render(r, orange))
        check("a look this Mac doesn't have is skipped", abs(missing.r - centre(orange).r) < 0.02, "\(missing)")

        r = EditRecipe(); r.shadows = 1
        check("lifting shadows brightens a dark grey",
              luma(render(r, solid(width: 8, height: 8, r: 0.2, g: 0.2, b: 0.2)!)) > 0.25, "")

        r = EditRecipe(); r.rotation = 90
        let turned = ImageEditingPipeline.render(r, source: gray)
        check("rotating 90° swaps the sides", turned?.width == 20 && turned?.height == 40, "\(String(describing: turned))")
        r.crop = CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
        let cropped = ImageEditingPipeline.render(r, source: gray)
        check("the crop is a fraction of the rotated photo", cropped?.width == 10 && cropped?.height == 20,
              "\(String(describing: cropped))")

        r = EditRecipe(); r.sharpness = 1; r.vignette = 1
        let same = ImageEditingPipeline.render(r, source: gray)
        check("sharpen and vignette keep the photo's size", same?.width == 40 && same?.height == 20, "")
        check("the vignette darkens the corners", luma(pixel(same!, x: 0, y: 0)) < luma(centre(same!)) - 0.05, "")

        let jpeg = ImageEditingPipeline.exportData(EditRecipe(), source: gray, format: "jpeg")
        let png = ImageEditingPipeline.exportData(EditRecipe(), source: gray, format: "png")
        check("exports JPEG and PNG", jpeg.starts(with: [0xFF, 0xD8]) && png.starts(with: [0x89, 0x50]), "")
    }

    // MARK: - Beside the photo

    static func folderSidecars(_ check: (String, Bool, String) -> Void) async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("imagethat-recipes-\(UUID().uuidString)")
        let sub = dir.appendingPathComponent("moved")
        try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let photoURL = dir.appendingPathComponent("photo.png")
        try? pngData(solid(width: 8, height: 8, r: 1, g: 0, b: 0)!).write(to: photoURL)
        let source = FolderSource(rootURL: dir)
        let photo = MediaItem(url: photoURL)

        do {
            check("folder: a photo without edits has no recipe", try await source.loadEditRecipe(for: photo) == nil, "")
            var recipe = EditRecipe()
            recipe.contrast = 1.3
            try await source.saveEditRecipe(recipe, for: photo)
            check("folder: a saved recipe reads back", try await source.loadEditRecipe(for: photo) == recipe, "")
            check("folder: the recipe file is hidden from the listing",
                  try await source.listMedia().map(\.name) == ["photo.png"], "")
            check("folder: the original is untouched",
                  (try? Data(contentsOf: photoURL)) == pngData(solid(width: 8, height: 8, r: 1, g: 0, b: 0)!), "")

            try await source.saveEditRecipe(EditRecipe(), for: photo)
            check("folder: saving an unedited recipe removes the file",
                  !FileManager.default.fileExists(atPath: dir.appendingPathComponent(".photo.png.edit.json").path), "")

            try await source.saveEditRecipe(recipe, for: photo)
            try await source.moveItem(photo, to: "moved")
            let moved = MediaItem(url: sub.appendingPathComponent("photo.png"))
            check("folder: the recipe moves with the photo", try await source.loadEditRecipe(for: moved) == recipe, "")
            try await source.deleteItem(moved)
            check("folder: deleting the photo deletes its recipe",
                  (try? FileManager.default.contentsOfDirectory(atPath: sub.path))?.isEmpty == true, "")
        } catch {
            check("folder recipes", false, error.localizedDescription)
        }
    }

    static func vaultSidecars(_ check: (String, Bool, String) -> Void) async {
        do {
            let bridge = try GocryptfsBridge(vaultPath: URL(fileURLWithPath: "/tmp/imagethat-test/vault"), password: "testpass123")
            let source = VaultSource(bridge: bridge)
            let name = "recipe-test-\(UUID().uuidString.prefix(8)).png"
            try bridge.writeFile(path: name, data: pngData(solid(width: 8, height: 8, r: 0, g: 1, b: 0)!))
            let photo = MediaItem(name: name, url: URL(string: name)!, mediaType: .image)
            let before = try await source.listMedia().count

            var recipe = EditRecipe()
            recipe.look = "builtin:sepia"
            try await source.saveEditRecipe(recipe, for: photo)
            check("vault: a saved recipe reads back", try await source.loadEditRecipe(for: photo) == recipe, "")
            check("vault: the recipe file is hidden from the listing", try await source.listMedia().count == before, "")
            recipe.exposure = -0.5
            try await source.saveEditRecipe(recipe, for: photo)
            check("vault: saving again replaces the recipe", try await source.loadEditRecipe(for: photo) == recipe, "")
            try await source.deleteItem(photo)
            check("vault: deleting the photo deletes its recipe",
                  (try? bridge.fileSize(path: EditRecipe.sidecarPath(for: name))) == nil, "")
        } catch {
            check("vault recipes", false, error.localizedDescription)
        }
    }

    // MARK: - Helpers

    struct RGB: CustomStringConvertible {
        let r, g, b: Double
        var description: String { String(format: "(%.2f, %.2f, %.2f)", r, g, b) }
    }

    static func solid(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    static func render(_ recipe: EditRecipe, _ image: CGImage) -> CGImage {
        ImageEditingPipeline.render(recipe, source: image) ?? image
    }

    static func pixel(_ image: CGImage, x: Int, y: Int) -> RGB {
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return RGB(r: Double(px[0]) / 255, g: Double(px[1]) / 255, b: Double(px[2]) / 255)
    }

    static func centre(_ image: CGImage) -> RGB { pixel(image, x: image.width / 2, y: image.height / 2) }

    static func luma(_ c: RGB) -> Double { 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b }
    static func luma(_ image: CGImage) -> Double { luma(centre(image)) }

    static func pngData(_ image: CGImage) -> Data {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) ?? Data()
    }
}
