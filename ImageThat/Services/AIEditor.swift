import CoreGraphics
import CSDBridge
import Foundation

public enum AIEditError: LocalizedError, Equatable {
    case libraryMissing
    case libraryFailed(String)
    case modelMissing
    case notEnoughMemory
    case cancelled
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .libraryMissing: return "This build of ImageThat doesn't include AI editing."
        case .libraryFailed(let why): return "AI editing couldn't start: \(why)"
        case .modelMissing: return "The AI model isn't downloaded yet."
        case .notEnoughMemory: return "AI editing needs a Mac with at least 16 GB of memory."
        case .cancelled: return "Cancelled."
        case .failed(let why): return "The edit failed: \(why)"
        }
    }
}

/// Edits a photo from a typed instruction, on this Mac, with a downloaded
/// model (FLUX.2 klein 4B) run by stable-diffusion.cpp.
///
/// Pixels go to the model and come back as memory buffers. The library is
/// allowed to read only the model's files and to write none (CSDBridge), so a
/// decrypted photo can't reach the disk through it.
public final class AIEditor: @unchecked Sendable {
    public static let shared = AIEditor()
    public static let modelID = "flux2-klein-4b"

    public struct Progress: Sendable, Equatable {
        public enum Stage: Sendable, Equatable { case loading, editing, finishing }
        public let stage: Stage
        public let step: Int
        public let steps: Int

        public init(stage: Stage, step: Int, steps: Int) {
            self.stage = stage
            self.step = step
            self.steps = steps
        }

        public var label: String {
            switch stage {
            case .loading: return "Loading the model…"
            case .editing: return steps > 0 ? "Editing, step \(min(step + 1, steps)) of \(steps)…" : "Editing…"
            case .finishing: return "Finishing…"
            }
        }
    }

    /// How large the edited picture is. The model works at about a megapixel
    /// at most; a larger photo is scaled down first.
    public enum Quality: String, CaseIterable, Sendable {
        case draft = "Draft"
        case standard = "Standard"

        var pixels: Double { self == .draft ? 500_000 : 1_000_000 }
    }

    private let work = DispatchQueue(label: "imagethat.ai-edit", qos: .userInitiated)
    private let lock = NSLock()
    private var editor: OpaquePointer?
    private var running = false
    private var cancelRequested = false
    private static let steps: Int32 = 4

    // MARK: - The library

    /// The library file, when this copy of the app has one: in the app bundle,
    /// or beside a development build.
    public static let libraryURL: URL? = {
        let name = "libstable-diffusion.dylib"
        var candidates: [URL] = []
        if let path = ProcessInfo.processInfo.environment["IMAGETHAT_SDLIB"] { candidates.append(URL(fileURLWithPath: path)) }
        if let frameworks = Bundle.main.privateFrameworksURL { candidates.append(frameworks.appendingPathComponent(name)) }
        // `swift build` puts the executable a few folders below the package.
        var dir = Bundle.main.executableURL?.deletingLastPathComponent()
        for _ in 0..<6 {
            guard let d = dir else { break }
            candidates.append(d.appendingPathComponent("build/\(name)"))
            dir = d.path == "/" ? nil : d.deletingLastPathComponent()
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }()

    /// True when this copy of the app can do AI edits at all.
    public static var isIncluded: Bool { libraryURL != nil }

    /// The model needs about 6 GB while it works.
    public static var hasEnoughMemory: Bool { ProcessInfo.processInfo.physicalMemory >= 15 * (1 << 30) }

    // MARK: - Sizes

    /// The size the model works at for a photo: the photo's shape, at most
    /// `maxPixels`, with sides that are multiples of 16.
    public static func workingSize(for size: CGSize, maxPixels: Double) -> (width: Int, height: Int) {
        let scale = min(1, (maxPixels / max(Double(size.width * size.height), 1)).squareRoot())
        func side(_ v: CGFloat) -> Int { max(16, Int((Double(v) * scale / 16).rounded()) * 16) }
        return (side(size.width), side(size.height))
    }

    /// The size of the result: the photo's exact shape at the working scale.
    public static func resultSize(for size: CGSize, maxPixels: Double) -> (width: Int, height: Int) {
        let scale = min(1, (maxPixels / max(Double(size.width * size.height), 1)).squareRoot())
        return (max(1, Int((Double(size.width) * scale).rounded())), max(1, Int((Double(size.height) * scale).rounded())))
    }

    /// `image` no larger than an edit at `quality` would return, so that a
    /// photo waiting its turn in the queue holds little memory.
    public static func prepared(_ image: CGImage, quality: Quality) -> CGImage {
        let size = resultSize(for: CGSize(width: image.width, height: image.height), maxPixels: quality.pixels)
        guard size.width < image.width,
              let ctx = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return ctx.makeImage() ?? image
    }

    // MARK: - The prompt

    /// Added to what the user typed when they want the photo kept true to
    /// the original: the model otherwise tends to restyle the whole picture.
    public static let realismPrompt = "Change only what is asked for and nothing else. Everything else stays identical "
        + "to the original photo: the same people, faces, skin, hair, bodies and clothing, the same objects, background, "
        + "framing, lighting and colours. Do not add, remove or alter anything that was not asked for. Photorealistic."

    /// What the model is told for a typed instruction.
    public static func prompt(for instruction: String, realistic: Bool) -> String {
        var text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard realistic, !text.isEmpty else { return text }
        if let last = text.last, !".!?".contains(last) { text += "." }
        return text + " " + realismPrompt
    }

    // MARK: - Editing

    /// The photo changed as `instruction` asks. `image` must be upright.
    /// Throws `AIEditError.cancelled` after `cancel()`.
    public func edit(_ image: CGImage, instruction: String, quality: Quality = .standard,
                     seed: Int64 = Int64.random(in: 0..<Int64(Int32.max)), models: AIModelStore? = nil,
                     progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws -> CGImage {
        let store: AIModelStore
        if let models { store = models } else { store = await AIModelStore.shared }
        return try await withCheckedThrowingContinuation { continuation in
            work.async {
                continuation.resume(with: Result {
                    try self.run(image, instruction, quality, seed, store, progress)
                })
            }
        }
    }

    /// Stops the edit in progress, if there is one.
    public func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return }
        cancelRequested = true
        if let editor { sdb_editor_cancel(editor) }
    }

    /// Frees the model's memory (several gigabytes). The next edit loads it again.
    public func unload() {
        work.async { self.free() }
    }

    /// The same, finished before it returns: stops any edit and waits for it.
    /// The app must do this before it quits, as the library aborts if the
    /// process exits with a model still loaded.
    public func unloadNow() {
        cancel()
        work.sync { self.free() }
    }

    private func free() {
        lock.lock()
        let old = editor
        editor = nil
        lock.unlock()
        if let old { sdb_editor_free(old) }
    }

    private func run(_ image: CGImage, _ instruction: String, _ quality: Quality, _ seed: Int64,
                     _ store: AIModelStore, _ progress: @escaping @Sendable (Progress) -> Void) throws -> CGImage {
        lock.lock()
        running = true
        cancelRequested = false
        lock.unlock()
        defer {
            lock.lock()
            running = false
            lock.unlock()
        }

        progress(Progress(stage: .loading, step: 0, steps: 0))
        let editor = try loadedEditor(store)
        try checkCancelled()

        let size = CGSize(width: image.width, height: image.height)
        let working = Self.workingSize(for: size, maxPixels: quality.pixels)
        guard var rgb = Self.rgb(of: image, width: working.width, height: working.height) else {
            throw AIEditError.failed("the photo could not be read")
        }
        defer { rgb.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }

        let box = Unmanaged.passRetained(ProgressBox(progress))
        defer { box.release() }
        var out: UnsafeMutablePointer<UInt8>?
        var outWidth: Int32 = 0, outHeight: Int32 = 0
        var message = [CChar](repeating: 0, count: 512)
        let code = rgb.withUnsafeBytes { pixels in
            sdb_editor_edit(editor, pixels.bindMemory(to: UInt8.self).baseAddress, Int32(working.width), Int32(working.height),
                            instruction, Self.steps, seed, { stage, completed, total, user in
                                guard let user, let stage else { return }
                                Unmanaged<ProgressBox>.fromOpaque(user).takeUnretainedValue()
                                    .report(String(cString: stage), Int(completed), Int(total))
                            }, box.toOpaque(), &out, &outWidth, &outHeight, &message, Int32(message.count))
        }
        if code == SDB_CANCELLED || (code != SDB_OK && wasCancelled) { throw AIEditError.cancelled }
        guard code == SDB_OK, let out else { throw AIEditError.failed(String(cString: message)) }
        let count = Int(outWidth) * Int(outHeight) * 3
        defer { sdb_free(out, count) }
        progress(Progress(stage: .finishing, step: 0, steps: 0))

        let result = Self.resultSize(for: size, maxPixels: quality.pixels)
        guard let edited = Self.image(rgb: out, width: Int(outWidth), height: Int(outHeight),
                                      drawnAt: result.width, result.height) else {
            throw AIEditError.failed("the result could not be read")
        }
        return edited
    }

    private var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelRequested
    }

    private func checkCancelled() throws {
        if wasCancelled { throw AIEditError.cancelled }
    }

    /// The editor, made on first use. Its weights load during the first edit.
    private func loadedEditor(_ store: AIModelStore) throws -> OpaquePointer {
        lock.lock()
        let existing = editor
        lock.unlock()
        if let existing { return existing }

        guard let library = Self.libraryURL else { throw AIEditError.libraryMissing }
        guard Self.hasEnoughMemory else { throw AIEditError.notEnoughMemory }
        guard let diffusion = store.path(of: Self.modelID, role: "diffusion"),
              let llm = store.path(of: Self.modelID, role: "llm"),
              let vae = store.path(of: Self.modelID, role: "vae") else { throw AIEditError.modelMissing }

        var message = [CChar](repeating: 0, count: 512)
        guard sdb_load(library.path, &message, Int32(message.count)) == 0 else {
            throw AIEditError.libraryFailed(String(cString: message))
        }
        guard let made = sdb_editor_create(diffusion, llm, vae, &message, Int32(message.count)) else {
            throw AIEditError.libraryFailed(String(cString: message))
        }
        lock.lock()
        editor = made
        lock.unlock()
        return made
    }

    // MARK: - Pixels

    /// `image` drawn at `width` × `height` as RGB bytes, rows top to bottom.
    public static func rgb(of image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            // Anything see-through is put on white.
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            rgb[i * 3] = rgba[i * 4]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        rgba.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
        return rgb
    }

    /// An image from RGB bytes, drawn at `outWidth` × `outHeight`.
    public static func image(rgb: UnsafePointer<UInt8>, width: Int, height: Int, drawnAt outWidth: Int, _ outHeight: Int) -> CGImage? {
        let data = Data(bytes: rgb, count: width * height * 3)
        guard let provider = CGDataProvider(data: data as CFData),
              let raw = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        // Redrawn so the result is an ordinary RGBA image at the photo's shape.
        guard let ctx = CGContext(data: nil, width: outWidth, height: outHeight, bitsPerComponent: 8, bytesPerRow: outWidth * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(raw, in: CGRect(x: 0, y: 0, width: outWidth, height: outHeight))
        return ctx.makeImage()
    }
}

/// Carries the progress closure through the C callback.
private final class ProgressBox {
    private let progress: @Sendable (AIEditor.Progress) -> Void
    init(_ progress: @escaping @Sendable (AIEditor.Progress) -> Void) { self.progress = progress }

    func report(_ stage: String, _ completed: Int, _ total: Int) {
        switch stage {
        case "sampling": progress(.init(stage: .editing, step: completed, steps: total))
        case "loading": progress(.init(stage: .loading, step: 0, steps: 0))
        default: break
        }
    }
}
