import Foundation
import CoreGraphics

/// The edits made to one photo, kept beside it so they can be undone.
///
/// Saved as JSON in a hidden file next to the photo (`.<name>.edit.json`), so
/// in a vault it is encrypted like the photo itself. Every app that shows the
/// photo applies the recipe on top of the untouched original. The keys are the
/// format: Android will read the same file, so rename none of them, and add
/// new ones with a default that leaves the photo unchanged.
public struct EditRecipe: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version = EditRecipe.currentVersion
    /// Exposure in stops, -2…2.
    public var exposure: Float = 0
    /// -1…1
    public var brightness: Float = 0
    /// 0…2, 1 = unchanged
    public var contrast: Float = 1
    /// 0…2, 1 = unchanged
    public var saturation: Float = 1
    /// -1…1: saturation that spares colours already saturated (and skin).
    public var vibrance: Float = 0
    /// -1…1: cooler to warmer.
    public var warmth: Float = 0
    /// -1…1: greener to more magenta.
    public var tint: Float = 0
    /// -1…1: darker to brighter highlights.
    public var highlights: Float = 0
    /// -1…1: darker to brighter shadows.
    public var shadows: Float = 0
    /// 0…1
    public var sharpness: Float = 0
    /// 0…1: darkens the corners.
    public var vignette: Float = 0
    /// A look (a colour lookup table) by id, see `LookLibrary`; nil = none.
    public var look: String?
    /// 0…1: how strongly the look is applied.
    public var lookAmount: Float = 1
    /// Clockwise: 0, 90, 180 or 270.
    public var rotation: Int = 0
    /// Fractions (0…1) of the rotated image, top-left origin; nil = no crop.
    public var crop: CGRect?
    /// A video's crop over time, by time; nil = `crop` throughout. The crop
    /// pans and zooms between them. `crop` is kept as the first one's, for
    /// what shows a still (thumbnails, apps that don't animate).
    public var cropKeys: [CropKey]?
    /// Seconds where a video starts and stops playing; nil = its own start, end.
    public var trimStart: Double?
    public var trimEnd: Double?

    public init() {}

    /// True when the recipe leaves the photo exactly as it is.
    public var isIdentity: Bool {
        var plain = self
        plain.version = EditRecipe.currentVersion
        if plain.look == nil { plain.lookAmount = 1 }
        return plain == EditRecipe()
    }

    /// Only the rotation and crop: all a video's edits are.
    public var geometry: EditRecipe {
        var r = EditRecipe()
        r.rotation = rotation
        r.crop = crop
        r.cropKeys = cropKeys
        r.trimStart = trimStart
        r.trimEnd = trimEnd
        return r
    }

    /// The crop `seconds` into a video, eased between its keyframes.
    public func crop(at seconds: Double) -> CGRect? {
        guard let keys = cropKeys, let first = keys.first, let last = keys.last else { return crop }
        if seconds <= first.time { return first.crop }
        if seconds >= last.time { return last.crop }
        let i = keys.lastIndex { $0.time <= seconds } ?? 0
        let a = keys[i], b = keys[i + 1]
        let u = (seconds - a.time) / max(b.time - a.time, 0.001)
        let e = CGFloat(u * u * (3 - 2 * u))
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * e }
        return CGRect(x: mix(a.crop.minX, b.crop.minX), y: mix(a.crop.minY, b.crop.minY),
                      width: mix(a.crop.width, b.crop.width), height: mix(a.crop.height, b.crop.height))
    }

    /// The size of a `size` picture once rotated and cropped.
    public func shownSize(of size: CGSize) -> CGSize {
        let turned = rotation % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
        guard let crop else { return turned }
        return CGSize(width: turned.width * crop.width, height: turned.height * crop.height)
    }

    /// This recipe with another's light, colour and look; its detail, rotation
    /// and crop stay.
    public func withColor(of other: EditRecipe) -> EditRecipe {
        var r = other
        r.version = version
        r.sharpness = sharpness
        r.vignette = vignette
        r.rotation = rotation
        r.crop = crop
        r.cropKeys = cropKeys
        r.trimStart = trimStart
        r.trimEnd = trimEnd
        return r
    }

    /// The hidden file beside `fileName` that holds its recipe. The leading dot
    /// keeps it out of every listing (Mac, Android, the web server).
    public static func sidecarName(for fileName: String) -> String {
        ".\(fileName).edit.json"
    }

    /// The sidecar's path beside `path`, a slash-separated path or bare name.
    public static func sidecarPath(for path: String) -> String {
        let name = (path as NSString).lastPathComponent
        let dir = (path as NSString).deletingLastPathComponent
        return dir.isEmpty ? sidecarName(for: name) : "\(dir)/\(sidecarName(for: name))"
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> EditRecipe {
        try JSONDecoder().decode(EditRecipe.self, from: data)
    }

    // Missing keys take their default, so a recipe written by an older or
    // simpler app still opens.
    private enum CodingKeys: String, CodingKey {
        case version, exposure, brightness, contrast, saturation, vibrance, warmth, tint
        case highlights, shadows, sharpness, vignette, look, lookAmount, rotation, crop
        case cropKeys, trimStart, trimEnd
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EditRecipe()
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? d.version
        exposure = try c.decodeIfPresent(Float.self, forKey: .exposure) ?? d.exposure
        brightness = try c.decodeIfPresent(Float.self, forKey: .brightness) ?? d.brightness
        contrast = try c.decodeIfPresent(Float.self, forKey: .contrast) ?? d.contrast
        saturation = try c.decodeIfPresent(Float.self, forKey: .saturation) ?? d.saturation
        vibrance = try c.decodeIfPresent(Float.self, forKey: .vibrance) ?? d.vibrance
        warmth = try c.decodeIfPresent(Float.self, forKey: .warmth) ?? d.warmth
        tint = try c.decodeIfPresent(Float.self, forKey: .tint) ?? d.tint
        highlights = try c.decodeIfPresent(Float.self, forKey: .highlights) ?? d.highlights
        shadows = try c.decodeIfPresent(Float.self, forKey: .shadows) ?? d.shadows
        sharpness = try c.decodeIfPresent(Float.self, forKey: .sharpness) ?? d.sharpness
        vignette = try c.decodeIfPresent(Float.self, forKey: .vignette) ?? d.vignette
        look = try c.decodeIfPresent(String.self, forKey: .look)
        lookAmount = try c.decodeIfPresent(Float.self, forKey: .lookAmount) ?? d.lookAmount
        rotation = try c.decodeIfPresent(Int.self, forKey: .rotation) ?? d.rotation
        crop = try c.decodeIfPresent(CGRect.self, forKey: .crop)
        cropKeys = try c.decodeIfPresent([CropKey].self, forKey: .cropKeys)
            .map { $0.sorted { $0.time < $1.time } }.flatMap { $0.isEmpty ? nil : $0 }
        trimStart = try c.decodeIfPresent(Double.self, forKey: .trimStart)
        trimEnd = try c.decodeIfPresent(Double.self, forKey: .trimEnd)
    }
}

/// A video's crop at one moment.
public struct CropKey: Codable, Equatable, Sendable {
    /// Seconds into the video.
    public var time: Double
    /// As `EditRecipe.crop`.
    public var crop: CGRect

    public init(time: Double, crop: CGRect) {
        self.time = time
        self.crop = crop
    }
}

/// A source that can keep an edit recipe beside each photo.
public protocol EditRecipeStore {
    /// The photo's saved recipe, or nil when it has none.
    func loadEditRecipe(for item: MediaItem) async throws -> EditRecipe?
    /// Saves the recipe beside the photo; nil or an identity recipe removes it.
    func saveEditRecipe(_ recipe: EditRecipe?, for item: MediaItem) async throws
}
