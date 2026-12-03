import CoreImage
import CoreGraphics

/// One-click Auto: macOS works out how the photo should be corrected, and the
/// result becomes ordinary slider values.
///
/// Core Image's `autoAdjustmentFilters` suggests a correction: vibrance, a
/// tone curve with shadow lift, and colour balance when it finds a face. Auto
/// copies that intent onto the sliders, so what it did is visible, can be
/// tweaked or reset, saves as an edit recipe, and renders the same on any app
/// that reads recipes. Rotation, crop, look, sharpness and vignette stay.
///
/// - Vibrance is macOS's own value (the same filter).
/// - Tone (exposure, contrast, shadows, highlights) is searched so our
///   renderer gives the same five brightness levels as macOS's correction,
///   near-black to near-white. A small cost on each slider keeps them near zero:
///   of the settings that match, the gentlest wins.
/// - Warmth and tint change only when macOS balanced a face. Measured on the
///   Kodak test photos (`IntegrationTest auto-report`), guessing a cast
///   without one made more photos worse than better, so Auto doesn't.
/// - Auto doesn't darken beyond what macOS suggests (it rarely does). Pulling
///   high midtones down fixed some over-bright copies on the Kodak photos but
///   wrecked a hazy, high-key one, so it was taken out. On a photo that is
///   already bright, Auto doesn't raise exposure or highlights either, which
///   macOS's white-point stretch would otherwise do.
public enum AutoEnhance {
    /// The photo's brightness spread and colour, measured on a small copy.
    public struct Stats: Equatable, Sendable {
        public var blacks: Double      // 2nd percentile luminance
        public var shadows: Double     // 10th percentile luminance
        public var midtones: Double    // median luminance
        public var highlights: Double  // 90th percentile luminance
        public var whites: Double      // 98th percentile luminance
        // A cast is a ratio: brightening a photo makes the same cast bigger in
        // absolute terms, so both are relative to the mean luminance.
        public var warmth: Double      // mean red minus blue, over mean luminance
        public var tint: Double        // mean green minus mean of red and blue, over mean luminance
        public var colorfulness: Double // mean of max minus min channel

        public func toneDistance(to o: Stats) -> Double {
            pow(blacks - o.blacks, 2) + pow(shadows - o.shadows, 2) + pow(midtones - o.midtones, 2)
                + pow(highlights - o.highlights, 2) + pow(whites - o.whites, 2)
        }

        public func colorDistance(to o: Stats) -> Double {
            pow(warmth - o.warmth, 2) + pow(tint - o.tint, 2)
        }

        /// How far apart two photos look overall.
        public func distance(to o: Stats) -> Double {
            toneDistance(to: o) + 0.5 * colorDistance(to: o) + pow(colorfulness - o.colorfulness, 2)
        }
    }

    /// Longest side of the copy that is analysed and matched.
    static let proxySide: CGFloat = 128
    /// A photo with midtones above this is already bright.
    static let brightMidtones = 0.55
    private static let context = CIContext(options: [.cacheIntermediates: false])

    typealias Knob = (key: WritableKeyPath<EditRecipe, Float>, range: ClosedRange<Float>, step: Float, neutral: Float)
    static let toneKnobs: [Knob] = [
        (\.exposure, -1.5...1.5, 0.3, 0),
        (\.contrast, 0.7...1.5, 0.1, 1),
        (\.shadows, -0.8...0.8, 0.2, 0),
        (\.highlights, -0.8...0.8, 0.2, 0),
    ]
    static let colorKnobs: [Knob] = [
        (\.warmth, -1...1, 0.2, 0),
        (\.tint, -1...1, 0.2, 0),
    ]

    /// `current` with its light and colour sliders set to macOS's correction
    /// for `source`; nil when macOS suggests no change.
    public static func recipe(for source: CGImage, current: EditRecipe = EditRecipe()) -> EditRecipe? {
        let proxy = proxyImage(CIImage(cgImage: source))
        guard let plan = plan(for: proxy) else { return nil }
        var fitted = EditRecipe()
        fitted.vibrance = plan.vibrance
        var knobs = toneKnobs
        if let own = stats(of: proxy), own.midtones > brightMidtones {
            knobs = knobs.map { knob in
                guard knob.key == \EditRecipe.exposure || knob.key == \EditRecipe.highlights else { return knob }
                return (knob.key, knob.range.lowerBound...0, knob.step, knob.neutral)
            }
        }
        fitted = fit(proxy, start: fitted, knobs: knobs) { $0.toneDistance(to: plan.goal) }
        if plan.balancesFace {
            fitted = fit(proxy, start: fitted, knobs: colorKnobs) { $0.colorDistance(to: plan.goal) }
        }

        var result = current
        result.exposure = fitted.exposure
        result.brightness = 0
        result.contrast = fitted.contrast
        result.saturation = 1
        result.highlights = fitted.highlights
        result.shadows = fitted.shadows
        result.warmth = fitted.warmth
        result.tint = fitted.tint
        result.vibrance = fitted.vibrance
        return result
    }

    /// What macOS suggests for `proxy`: its result measured, its vibrance, and
    /// whether it balanced a face. nil when it suggests nothing.
    public struct Plan {
        public var goal: Stats
        public var vibrance: Float
        public var balancesFace: Bool
    }

    public static func plan(for proxy: CIImage) -> Plan? {
        let filters = proxy.autoAdjustmentFilters(options: [.redEye: false])
        guard !filters.isEmpty else { return nil }
        var target = proxy
        var vibrance: Float = 0
        for filter in filters {
            if filter.name == "CIVibrance", let amount = filter.value(forKey: "inputAmount") as? NSNumber {
                vibrance = (amount.floatValue * 100).rounded() / 100
            }
            filter.setValue(target, forKey: kCIInputImageKey)
            if let out = filter.outputImage { target = out }
        }
        guard let goal = stats(of: target.cropped(to: proxy.extent)) else { return nil }
        return Plan(goal: goal, vibrance: vibrance,
                    balancesFace: filters.contains { $0.name == "CIFaceBalance" })
    }

    /// The `knobs`, starting from `start`, that make `cost` of our render of
    /// `proxy` smallest, plus a small cost per slider away from neutral: a
    /// coordinate search that keeps stepping while it helps and halves the
    /// step each round. Values are rounded to whole slider points.
    static func fit(_ proxy: CIImage, start: EditRecipe, knobs: [Knob], cost: (Stats) -> Double) -> EditRecipe {
        func total(_ r: EditRecipe) -> Double {
            guard let s = stats(of: ImageEditingPipeline.apply(r, to: proxy)) else { return .infinity }
            let effort = knobs.reduce(0.0) { $0 + pow(Double(r[keyPath: $1.key] - $1.neutral), 2) }
            return cost(s) + 0.0004 * effort
        }
        var best = start
        var bestCost = total(best)
        var scale: Float = 1
        for _ in 0..<5 {
            for knob in knobs {
                for direction: Float in [1, -1] {
                    var moved = false
                    while true {
                        var trial = best
                        let value = trial[keyPath: knob.key] + direction * knob.step * scale
                        let clamped = min(max(value, knob.range.lowerBound), knob.range.upperBound)
                        guard clamped != trial[keyPath: knob.key] else { break }
                        trial[keyPath: knob.key] = clamped
                        let c = total(trial)
                        guard c < bestCost else { break }
                        best = trial
                        bestCost = c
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

    /// The tone and colour sliders, from none, that bring `proxy` closest to
    /// `goal` overall. For tests and the report.
    public static func fit(_ proxy: CIImage, to goal: Stats) -> EditRecipe {
        let tone = fit(proxy, start: EditRecipe(), knobs: toneKnobs) { $0.toneDistance(to: goal) }
        return fit(proxy, start: tone, knobs: colorKnobs) { $0.colorDistance(to: goal) }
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
        return Stats(blacks: pct(0.02), shadows: pct(0.1), midtones: pct(0.5), highlights: pct(0.9), whites: pct(0.98),
                     warmth: warm / n / meanLuma, tint: tint / n / meanLuma, colorfulness: colorful / n)
    }
}
