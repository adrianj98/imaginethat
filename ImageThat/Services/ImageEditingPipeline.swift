import AppKit
import CoreImage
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

    /// Renders the edited image from a source CGImage.
    /// `includeCrop: false` renders the whole rotated frame for the crop editor.
    func render(source: CGImage, includeCrop: Bool = true) -> NSImage {
        let cg = Self.render(recipe, source: source, includeCrop: includeCrop) ?? source
        return NSImage(cgImage: cg, size: NSZeroSize)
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

    /// One context for every render: making one per frame is slow, and it
    /// caches GPU state between slider moves.
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// The photo with `recipe` applied, or nil if Core Image could not render.
    public static func render(_ recipe: EditRecipe, source: CGImage, includeCrop: Bool = true,
                       looks: LookLibrary = .shared) -> CGImage? {
        let image = apply(recipe, to: CIImage(cgImage: source), includeCrop: includeCrop, looks: looks)
        return context.createCGImage(image, from: image.extent)
    }

    public static func exportData(_ recipe: EditRecipe, source: CGImage, format: String) -> Data {
        guard let cg = render(recipe, source: source) else { return Data() }
        let bitmap = NSBitmapImageRep(cgImage: cg)
        if format.lowercased() == "png" {
            return bitmap.representation(using: .png, properties: [:]) ?? Data()
        }
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.92]) ?? Data()
    }

    /// The order is part of the recipe format: light, then colour, then the
    /// look, then detail, then geometry.
    public static func apply(_ r: EditRecipe, to input: CIImage, includeCrop: Bool = true,
                      looks: LookLibrary = .shared) -> CIImage {
        var image = input

        if r.exposure != 0 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: r.exposure])
        }

        if r.warmth != 0 || r.tint != 0 {
            // Telling Core Image the light was bluer than it was warms the photo.
            image = image.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500 + CGFloat(r.warmth) * 3000, y: CGFloat(r.tint) * 100),
                "inputTargetNeutral": CIVector(x: 6500, y: 0),
            ])
        }

        if r.highlights != 0 || r.shadows != 0 {
            // A tone curve through fixed points: easy to repeat exactly elsewhere.
            image = image.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0),
                "inputPoint1": CIVector(x: 0.25, y: 0.25 + CGFloat(r.shadows) * 0.2),
                "inputPoint2": CIVector(x: 0.5, y: 0.5),
                "inputPoint3": CIVector(x: 0.75, y: 0.75 + CGFloat(r.highlights) * 0.2),
                "inputPoint4": CIVector(x: 1, y: 1),
            ])
        }

        if r.brightness != 0 || r.contrast != 1 || r.saturation != 1 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: r.brightness,
                kCIInputContrastKey: r.contrast,
                kCIInputSaturationKey: r.saturation,
            ])
        }

        if r.vibrance != 0 {
            image = image.applyingFilter("CIVibrance", parameters: ["inputAmount": r.vibrance])
        }

        if let id = r.look, r.lookAmount > 0, let look = looks.look(id: id) {
            let looked = image.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": look.cube.dimension,
                "inputCubeData": look.cube.data,
                "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!,
            ])
            image = r.lookAmount >= 1 ? looked : looked.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: image,
                kCIInputTimeKey: 1 - r.lookAmount,
            ])
        }

        if r.sharpness != 0 {
            image = image.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: r.sharpness])
        }

        if r.vignette != 0 {
            image = image.applyingFilter("CIVignette", parameters: [
                kCIInputIntensityKey: r.vignette * 1.5,
                kCIInputRadiusKey: 1.5,
            ])
        }

        // Filters may grow the extent (sharpen, vignette); keep the photo's frame.
        image = image.cropped(to: input.extent)

        // Rotation, clockwise (Core Image's positive angle turns counterclockwise)
        if r.rotation != 0 {
            let radians = -CGFloat(r.rotation) * .pi / 180
            image = image.transformed(by: CGAffineTransform(rotationAngle: radians))
        }

        if includeCrop, let crop = r.crop {
            let extent = image.extent
            let rect = CGRect(x: extent.minX + crop.minX * extent.width,
                              y: extent.minY + (1 - crop.maxY) * extent.height,
                              width: crop.width * extent.width,
                              height: crop.height * extent.height).integral
            image = image.cropped(to: rect.intersection(extent))
        }

        return image
    }
}
