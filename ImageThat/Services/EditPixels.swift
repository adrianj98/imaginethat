import Accelerate
import AppKit
import CLibGocryptfs
import CoreGraphics

/// A photo's pixels, ready for the Go editing engine (core/edit), which Android
/// uses too. Held in memory only, and wiped when done.
public final class EditPixels: @unchecked Sendable {
    public let width: Int
    public let height: Int
    private let data: UnsafeMutablePointer<UInt8>
    private let hasAlpha: Bool
    private var stride: Int { width * 4 }

    /// `maxSide` shrinks a larger photo, for a quick preview.
    public init?(_ image: CGImage, maxSide: Int? = nil) {
        let side = max(image.width, image.height)
        let scale = maxSide.map { min(1, CGFloat($0) / CGFloat(side)) } ?? 1
        width = max(Int((CGFloat(image.width) * scale).rounded()), 1)
        height = max(Int((CGFloat(image.height) * scale).rounded()), 1)
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: hasAlpha = false
        default: hasAlpha = true
        }
        let count = width * height * 4
        data = .allocate(capacity: count)
        data.initialize(repeating: 0, count: count)
        guard let ctx = CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        if hasAlpha {
            var buffer = vImage_Buffer(data: data, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
            vImageUnpremultiplyData_RGBA8888(&buffer, &buffer, vImage_Flags(kvImageNoFlags))
        }
    }

    deinit {
        memset_s(data, width * height * 4, 0, width * height * 4)
        data.deallocate()
    }

    /// The photo with `recipe` applied. A look that isn't installed is skipped.
    public func render(_ recipe: EditRecipe, includeCrop: Bool = true, looks: LookLibrary = .shared) -> CGImage? {
        guard let json = Self.json(recipe) else { return nil }
        let look = recipe.look.flatMap { looks.look(id: $0)?.cube }
        var w: Int32 = 0, h: Int32 = 0
        func call(_ cube: UnsafeMutablePointer<Float>?, _ size: Int) -> DecryptResult {
            json.withCString {
                GocryptfsEditRender(data, Int32(width), Int32(height), Int32(stride), UnsafeMutablePointer(mutating: $0),
                                    cube, Int32(size), includeCrop ? 0 : 1, &w, &h)
            }
        }
        let result: DecryptResult
        if let look {
            result = look.data.withUnsafeBytes {
                call(UnsafeMutablePointer(mutating: $0.bindMemory(to: Float.self).baseAddress), look.dimension)
            }
        } else {
            result = call(nil, 0)
        }
        guard result.error == nil, let pixels = result.data else {
            GocryptfsFreeDecryptResult(result)
            return nil
        }
        // The image owns the engine's buffer, which is wiped when it goes.
        guard let provider = CGDataProvider(dataInfo: nil, data: pixels, size: Int(result.size), releaseData: { _, bytes, size in
            GocryptfsFreeDecryptResult(DecryptResult(data: UnsafeMutableRawPointer(mutating: bytes), size: Int64(size), error: nil))
        }) else {
            GocryptfsFreeDecryptResult(result)
            return nil
        }
        let alpha: CGImageAlphaInfo = hasAlpha ? .last : .noneSkipLast
        return CGImage(width: Int(w), height: Int(h), bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Int(w) * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// `current` with its light and colour sliders set to suit the photo; nil
    /// when it needs nothing. Other settings stay.
    public func auto(_ current: EditRecipe = EditRecipe()) -> EditRecipe? {
        guard let json = Self.json(current),
              let out = json.withCString({
                  GocryptfsEditAuto(data, Int32(width), Int32(height), Int32(stride), UnsafeMutablePointer(mutating: $0))
              }) else { return nil }
        defer { free(out) }
        return try? EditRecipe.decode(Data(String(cString: out).utf8))
    }

    fileprivate static func json(_ recipe: EditRecipe) -> String? {
        (try? recipe.encoded()).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// A one-tap colour correction, applied to a recipe.
public struct EditPreset: Decodable, Identifiable, Sendable {
    public let name: String
    /// The recipe with the preset's light and colour; everything else is kept.
    public let recipe: EditRecipe
    public var id: String { name }

    /// The engine's presets (core/edit/preset.go), applied to `recipe`.
    public static func all(for recipe: EditRecipe) -> [EditPreset] {
        guard let json = EditPixels.json(recipe),
              let out = json.withCString({ GocryptfsEditPresets(UnsafeMutablePointer(mutating: $0)) }) else { return [] }
        defer { free(out) }
        return (try? JSONDecoder().decode([EditPreset].self, from: Data(String(cString: out).utf8))) ?? []
    }
}

/// Draws the photo being edited without holding up the sliders: a small copy at
/// once, then the full size when the settings rest. Settings passed while one
/// is drawn are skipped.
@MainActor
public final class EditPreview {
    private nonisolated static let side = 2048
    private struct Job {
        let recipe: EditRecipe
        let includeCrop: Bool
        let deliver: (NSImage) -> Void
    }

    private var source: CGImage?
    private var small: EditPixels?
    private var waiting: Job?
    private var worker: Task<Void, Never>?

    nonisolated public init() {}

    public func show(_ recipe: EditRecipe, of image: CGImage, includeCrop: Bool, deliver: @escaping (NSImage) -> Void) {
        if source !== image {
            stop()
            source = image
        }
        waiting = Job(recipe: recipe, includeCrop: includeCrop, deliver: deliver)
        if worker == nil { worker = Task { await work(on: image) } }
    }

    /// Nothing is delivered after this.
    public func stop() {
        worker?.cancel()
        worker = nil
        waiting = nil
        small = nil
        source = nil
    }

    private func work(on image: CGImage) async {
        let full = CGSize(width: image.width, height: image.height)
        let shrunk = max(image.width, image.height) > Self.side
        if small == nil {
            let pixels = await Task.detached(priority: .userInitiated) { EditPixels(image, maxSide: Self.side) }.value
            if Task.isCancelled { return }
            small = pixels
        }
        while let job = waiting, let pixels = small {
            waiting = nil
            if let cg = await Self.draw(job, pixels) {
                if Task.isCancelled { return }
                // Shown at the photo's own size, so zoom and crop don't jump.
                let k = full.width / CGFloat(pixels.width)
                job.deliver(NSImage(cgImage: cg, size: NSSize(width: (CGFloat(cg.width) * k).rounded(),
                                                              height: (CGFloat(cg.height) * k).rounded())))
            }
            if Task.isCancelled { return }
            guard shrunk, waiting == nil else { continue }
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
            guard waiting == nil else { continue }
            let cg = await Task.detached(priority: .userInitiated) {
                EditPixels(image)?.render(job.recipe, includeCrop: job.includeCrop)
            }.value
            if Task.isCancelled { return }
            if let cg, waiting == nil { job.deliver(NSImage(cgImage: cg, size: .zero)) }
        }
        worker = nil
    }

    private static func draw(_ job: Job, _ pixels: EditPixels) async -> CGImage? {
        let recipe = job.recipe, includeCrop = job.includeCrop
        return await Task.detached(priority: .userInitiated) { pixels.render(recipe, includeCrop: includeCrop) }.value
    }
}
