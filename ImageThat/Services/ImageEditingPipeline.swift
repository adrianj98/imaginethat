import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Combine

public final class ImageEditingPipeline: NSObject, ObservableObject {
    @Published var exposure: Float = 0        // stops, -2…2
    @Published var brightness: Float = 0      // -1…1
    @Published var contrast: Float = 1        // 0…2
    @Published var saturation: Float = 1      // 0…2
    @Published var vibrance: Float = 0        // -1…1
    @Published var warmth: Float = 0          // -1…1
    @Published var tint: Float = 0            // -1…1
    @Published var highlights: Float = 0      // -1…1
    @Published var shadows: Float = 0         // -1…1
    @Published var sharpness: Float = 0       // 0…1
    @Published var vignette: Float = 0        // 0…1
    @Published var look: String? = nil        // a LookLibrary id
    @Published var lookAmount: Float = 1      // 0…1
    @Published var rotation: Int = 0          // 0, 90, 180, 270
    /// Crop as fractions (0…1) of the rotated image, top-left origin; nil = no crop.
    @Published var cropRect: CGRect? = nil
    /// A video's crop keyframes; while there are any, `cropRect` is only the
    /// crop on screen, at the playhead.
    @Published var cropKeys: [CropKey]? = nil
    @Published var trimStart: Double? = nil
    @Published var trimEnd: Double? = nil

    /// The recipe the photo had when editing began (its saved edits, or none).
    private(set) var savedRecipe = EditRecipe()

    var isModified: Bool { !recipe.isIdentity }

    /// True when the sliders differ from the photo's saved edits.
    var hasUnsavedChanges: Bool { recipe != savedRecipe }

    /// The current settings as a recipe, and back.
    var recipe: EditRecipe {
        get {
            var r = EditRecipe()
            r.exposure = exposure; r.brightness = brightness; r.contrast = contrast
            r.saturation = saturation; r.vibrance = vibrance; r.warmth = warmth; r.tint = tint
            r.highlights = highlights; r.shadows = shadows; r.sharpness = sharpness
            r.vignette = vignette; r.look = look; r.lookAmount = lookAmount
            r.rotation = rotation; r.crop = cropKeys?.first?.crop ?? cropRect
            r.cropKeys = cropKeys; r.trimStart = trimStart; r.trimEnd = trimEnd
            return r
        }
        set {
            exposure = newValue.exposure; brightness = newValue.brightness; contrast = newValue.contrast
            saturation = newValue.saturation; vibrance = newValue.vibrance; warmth = newValue.warmth
            tint = newValue.tint; highlights = newValue.highlights; shadows = newValue.shadows
            sharpness = newValue.sharpness; vignette = newValue.vignette; look = newValue.look
            lookAmount = newValue.lookAmount; rotation = newValue.rotation; cropRect = newValue.crop
            cropKeys = newValue.cropKeys; trimStart = newValue.trimStart; trimEnd = newValue.trimEnd
        }
    }

    /// Starts editing from the photo's saved edits.
    func begin(with saved: EditRecipe?) {
        savedRecipe = saved ?? EditRecipe()
        recipe = savedRecipe
    }

    /// Makes `rect` the crop at `seconds`: a new keyframe, or the one there.
    func setCropKey(at seconds: Double, _ rect: CGRect) {
        var keys = cropKeys ?? []
        if let i = keys.firstIndex(where: { abs($0.time - seconds) < 0.05 }) {
            keys[i].crop = rect
        } else {
            keys.append(CropKey(time: seconds, crop: rect))
            keys.sort { $0.time < $1.time }
        }
        cropKeys = keys
        cropRect = rect
    }

    func removeCropKey(near seconds: Double) {
        guard var keys = cropKeys, let i = keys.firstIndex(where: { abs($0.time - seconds) < 0.05 }) else { return }
        keys.remove(at: i)
        cropKeys = keys.isEmpty ? nil : keys
    }

    /// Reset all edits to defaults (an unedited photo, not the saved edits).
    func reset() {
        recipe = EditRecipe()
    }

    /// `recipe` is saved now; the settings stay as they are.
    func markSaved(_ recipe: EditRecipe) {
        savedRecipe = recipe
    }

    /// Forgets the saved edits too, for the next photo.
    func clear() {
        savedRecipe = EditRecipe()
        recipe = savedRecipe
    }

    // MARK: - Rendering a recipe

    /// The photo with `recipe` applied, or nil if it could not be rendered.
    public static func render(_ recipe: EditRecipe, source: CGImage, includeCrop: Bool = true,
                              looks: LookLibrary = .shared) -> CGImage? {
        EditPixels(source)?.render(recipe, includeCrop: includeCrop, looks: looks)
    }

    /// The edited photo as a JPEG or PNG file, with the date, place and camera
    /// recorded in `original`, the photo's own file. Empty if it fails.
    public static func exportData(_ recipe: EditRecipe, source: CGImage, format: String, original: Data? = nil) -> Data {
        guard let cg = render(recipe, source: source) else { return Data() }
        let type = format.lowercased() == "png" ? UTType.png : UTType.jpeg
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return Data() }
        var properties = original.map { details(of: $0) } ?? [:]
        properties[kCGImageDestinationLossyCompressionQuality] = 0.92
        CGImageDestinationAddImage(dest, cg, properties as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : Data()
    }

    /// What a photo's file records about it, less what editing makes untrue:
    /// the pixels are upright and may be a different size.
    private static func details(of file: Data) -> [CFString: Any] {
        guard let source = CGImageSourceCreateWithData(file as CFData, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return [:] }
        var kept: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyExifAuxDictionary, kCGImagePropertyGPSDictionary,
                    kCGImagePropertyTIFFDictionary, kCGImagePropertyIPTCDictionary] {
            guard var part = all[key] as? [CFString: Any] else { continue }
            part[kCGImagePropertyExifPixelXDimension] = nil
            part[kCGImagePropertyExifPixelYDimension] = nil
            part[kCGImagePropertyExifColorSpace] = nil
            if key == kCGImagePropertyTIFFDictionary { part[kCGImagePropertyTIFFOrientation] = 1 }
            kept[key] = part
        }
        return kept
    }
}
