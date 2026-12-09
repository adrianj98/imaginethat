import AppKit
import CoreGraphics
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
            r.rotation = rotation; r.crop = cropRect
            return r
        }
        set {
            exposure = newValue.exposure; brightness = newValue.brightness; contrast = newValue.contrast
            saturation = newValue.saturation; vibrance = newValue.vibrance; warmth = newValue.warmth
            tint = newValue.tint; highlights = newValue.highlights; shadows = newValue.shadows
            sharpness = newValue.sharpness; vignette = newValue.vignette; look = newValue.look
            lookAmount = newValue.lookAmount; rotation = newValue.rotation; cropRect = newValue.crop
        }
    }

    /// Starts editing from the photo's saved edits.
    func begin(with saved: EditRecipe?) {
        savedRecipe = saved ?? EditRecipe()
        recipe = savedRecipe
    }

    /// Export rendered image as PNG or JPEG bytes.
    func exportData(source: CGImage, format: String = "jpeg") -> Data {
        Self.exportData(recipe, source: source, format: format)
    }

    /// Reset all edits to defaults (an unedited photo, not the saved edits).
    func reset() {
        recipe = EditRecipe()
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

    public static func exportData(_ recipe: EditRecipe, source: CGImage, format: String) -> Data {
        guard let cg = render(recipe, source: source) else { return Data() }
        let bitmap = NSBitmapImageRep(cgImage: cg)
        if format.lowercased() == "png" {
            return bitmap.representation(using: .png, properties: [:]) ?? Data()
        }
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.92]) ?? Data()
    }
}
