import CoreImage
import CoreGraphics

/// One-click Auto: macOS works out how the photo should be corrected, and the
/// result becomes ordinary slider values.
///
/// Core Image's `autoAdjustmentFilters` (face-aware colour balance, vibrance,
/// tone curve, highlights and shadows) is applied to a small copy of the photo.
/// Then the edit sliders are searched for the values that make our own
/// renderer match that copy. Auto therefore only ever sets sliders: what it did
/// is visible, can be tweaked, saves as an edit recipe, and renders the same
/// on any app that reads recipes. Rotation, crop, look, sharpness and vignette
/// are left as they are. A photo without faces also has its colour cast
/// halved, which macOS's correction doesn't do.
public enum AutoEnhance {
    /// The photo's brightness spread and colour, measured on a small copy.
    public struct Stats: Equatable, Sendable {
        public var shadows: Double     // 10th percentile luminance
        public var midtones: Double    // median luminance
        public var highlights: Double  // 90th percentile luminance
        // A cast is a ratio: brightening a photo makes the same cast bigger in
        // absolute terms, so both are relative to the mean luminance.
        public var warmth: Double      // mean red minus blue, over mean luminance
        public var tint: Double        // mean green minus mean of red and blue, over mean luminance
        public var colorfulness: Double // mean of max minus min channel

        /// How far apart two photos look, weighting a colour cast above a
        /// small tone difference because it shows more.
        func distance(to o: Stats) -> Double {
            let tone = pow(shadows - o.shadows, 2) + pow(midtones - o.midtones, 2) + pow(highlights - o.highlights, 2)
            let color = (pow(warmth - o.warmth, 2) + pow(tint - o.tint, 2)) * 0.25
            return tone + 2 * color + pow(colorfulness - o.colorfulness, 2)
        }
    }

    /// Longest side of the copy that is analysed and matched.
    static let proxySide: CGFloat = 128

    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// `current` with its light and colour sliders set to Apple's correction
    /// for `source`; nil when macOS suggests no change.
    public static func recipe(for source: CGImage, current: EditRecipe = EditRecipe()) -> EditRecipe? {
        let proxy = proxyImage(CIImage(cgImage: source))
        let filters = proxy.autoAdjustmentFilters(options: [.redEye: false])
        guard !filters.isEmpty else { return nil }
        var target = proxy
        for filter in filters {
            filter.setValue(target, forKey: kCIInputImageKey)
            if let out = filter.outputImage { target = out }
        }
        guard var goal = stats(of: target.cropped(to: proxy.extent)) else { return nil }
        // macOS balances colour only by skin tones (CIFaceBalance). Without a
        // face, take an overall colour cast half-way to neutral: enough to fix
        // a blue indoor shot, not so much that a sunset turns grey.
        if !filters.contains(where: { $0.name == "CIFaceBalance" }) {
            goal.warmth *= 0.5
            goal.tint *= 0.5
        }
        let fitted = fit(proxy, to: goal)

        var result = current
        result.exposure = fitted.exposure
        result.brightness = fitted.brightness
        result.contrast = fitted.contrast
        result.saturation = fitted.saturation
        result.highlights = fitted.highlights
        result.shadows = fitted.shadows
        result.warmth = fitted.warmth
        result.tint = fitted.tint
        result.vibrance = fitted.vibrance
        return result
    }

    /// The sliders, starting from none, that bring `proxy` closest to `goal`:
    /// a coordinate search, halving the step each round. Values are rounded to
    /// whole slider points so the panel shows tidy numbers.
    public static func fit(_ proxy: CIImage, to goal: Stats) -> EditRecipe {
        typealias Knob = (key: WritableKeyPath<EditRecipe, Float>, range: ClosedRange<Float>, step: Float)
        let knobs: [Knob] = [
            (\.exposure, -1.5...1.5, 0.4),
            (\.shadows, -0.8...0.8, 0.3),
            (\.highlights, -0.8...0.8, 0.3),
            (\.warmth, -1...1, 0.3),
            (\.tint, -1...1, 0.3),
            (\.vibrance, -0.6...0.8, 0.3),
        ]
        var best = EditRecipe()
        var bestDistance = distance(best, proxy, goal)
        var scale: Float = 1
        for _ in 0..<5 {
            for knob in knobs {
                // Keep stepping one way while it helps, so a slider can travel
                // its whole range in one round.
                for direction: Float in [1, -1] {
                    var moved = false
                    while true {
                        var trial = best
                        let value = trial[keyPath: knob.key] + direction * knob.step * scale
                        let clamped = min(max(value, knob.range.lowerBound), knob.range.upperBound)
                        guard clamped != trial[keyPath: knob.key] else { break }
                        trial[keyPath: knob.key] = clamped
                        let d = distance(trial, proxy, goal)
                        guard d < bestDistance else { break }
                        best = trial
                        bestDistance = d
                        moved = true
                    }
                    if moved { break }
                }
            }
            scale /= 2
        }
        for knob in knobs { best[keyPath: knob.key] = (best[keyPath: knob.key] * 100).rounded() / 100 }
        return best
    }

    private static func distance(_ recipe: EditRecipe, _ proxy: CIImage, _ goal: Stats) -> Double {
        guard let s = stats(of: ImageEditingPipeline.apply(recipe, to: proxy)) else { return .infinity }
        return s.distance(to: goal)
    }

    public static func proxyImage(_ image: CIImage) -> CIImage {
        let side = max(image.extent.width, image.extent.height)
        guard side > proxySide else { return image }
        let scale = proxySide / side
        let scaled = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale])
        // Move to the origin so every render of the copy reads the same pixels.
        let moved = scaled.transformed(by: CGAffineTransform(translationX: -scaled.extent.minX, y: -scaled.extent.minY))
        return moved.cropped(to: CGRect(x: 0, y: 0, width: moved.extent.width.rounded(.down),
                                        height: moved.extent.height.rounded(.down)))
    }

    public static func stats(of image: CIImage) -> Stats? {
        let extent = image.extent.integral
        let w = Int(extent.width), h = Int(extent.height)
        guard w > 0, h > 0, w * h <= 1 << 20 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        context.render(image, toBitmap: &px, rowBytes: w * 4, bounds: extent, format: .RGBA8,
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
        return Stats(shadows: pct(0.1), midtones: pct(0.5), highlights: pct(0.9),
                     warmth: warm / n / meanLuma, tint: tint / n / meanLuma, colorfulness: colorful / n)
    }
}
