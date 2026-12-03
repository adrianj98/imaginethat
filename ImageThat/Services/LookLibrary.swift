import Foundation
import simd

/// A 3D colour lookup table in Core Image's layout: `dimension`³ entries of
/// RGBA Float32, red changing fastest, then green, then blue.
public struct ColorCube: Equatable, Sendable {
    public let dimension: Int
    public let data: Data

    public init(dimension: Int, data: Data) {
        self.dimension = dimension
        self.data = data
    }

    /// Builds a cube by sending every grid point through `transform` (0…1 RGB).
    public static func generate(dimension: Int = 33, _ transform: (SIMD3<Float>) -> SIMD3<Float>) -> ColorCube {
        var floats = [Float]()
        floats.reserveCapacity(dimension * dimension * dimension * 4)
        let step = 1 / Float(dimension - 1)
        for b in 0..<dimension {
            for g in 0..<dimension {
                for r in 0..<dimension {
                    let out = transform(SIMD3(Float(r) * step, Float(g) * step, Float(b) * step))
                    let c = simd_clamp(out, SIMD3(repeating: 0), SIMD3(repeating: 1))
                    floats += [c.x, c.y, c.z, 1]
                }
            }
        }
        return ColorCube(dimension: dimension, data: floats.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}

public enum CubeFileError: Error, Equatable, LocalizedError {
    case missingSize
    case unsupportedSize(Int)
    case unsupported(String)
    case badLine(Int)
    case wrongCount(expected: Int, found: Int)

    public var errorDescription: String? {
        switch self {
        case .missingSize: return "The file has no LUT_3D_SIZE line."
        case .unsupportedSize(let n): return "A LUT size of \(n) isn't supported (2 to 64)."
        case .unsupported(let what): return "\(what) isn't supported."
        case .badLine(let n): return "Line \(n) isn't three numbers."
        case .wrongCount(let expected, let found): return "Expected \(expected) colours, found \(found)."
        }
    }
}

/// Reads Adobe/Resolve `.cube` 3D LUT files, the usual format for looks.
public enum CubeFile {
    public static func parse(_ text: String) throws -> (title: String?, cube: ColorCube) {
        var size: Int?
        var title: String?
        var floats = [Float]()
        var lineNumber = 0
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            lineNumber += 1
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            switch parts[0] {
            case "TITLE":
                title = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            case "LUT_3D_SIZE":
                guard parts.count == 2, let n = Int(parts[1]) else { throw CubeFileError.badLine(lineNumber) }
                guard (2...64).contains(n) else { throw CubeFileError.unsupportedSize(n) }
                size = n
                floats.reserveCapacity(n * n * n * 4)
            case "LUT_1D_SIZE":
                throw CubeFileError.unsupported("A 1D LUT")
            case "DOMAIN_MIN", "DOMAIN_MAX":
                let want: Float = parts[0] == "DOMAIN_MIN" ? 0 : 1
                guard parts.count == 4, parts.dropFirst().allSatisfy({ Float($0) == want }) else {
                    throw CubeFileError.unsupported("An input range other than 0 to 1")
                }
            case "LUT_3D_INPUT_RANGE":
                guard parts.count == 3, Float(parts[1]) == 0, Float(parts[2]) == 1 else {
                    throw CubeFileError.unsupported("An input range other than 0 to 1")
                }
            default:
                guard size != nil else {
                    // Unknown keywords before the size line are metadata.
                    if Float(parts[0]) == nil { continue }
                    throw CubeFileError.missingSize
                }
                guard parts.count == 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else {
                    throw CubeFileError.badLine(lineNumber)
                }
                floats += [r, g, b, 1]
            }
        }
        guard let size else { throw CubeFileError.missingSize }
        let expected = size * size * size
        guard floats.count / 4 == expected else {
            throw CubeFileError.wrongCount(expected: expected, found: floats.count / 4)
        }
        return (title, ColorCube(dimension: size, data: floats.withUnsafeBufferPointer { Data(buffer: $0) }))
    }
}

/// A named colour look the user can apply to a photo.
public struct Look: Identifiable, Equatable, Sendable {
    /// Stored in the edit recipe: `builtin:<key>` or `file:<file name>`.
    public let id: String
    public let name: String
    public let cube: ColorCube
}

/// The looks on offer: a few built in, plus every `.cube` file the user puts
/// in `~/.imagethat/looks`. Adding a file adds a look; no code changes.
public final class LookLibrary: @unchecked Sendable {
    public static let shared = LookLibrary(folder: AppPaths.looksDir)

    public let folder: URL
    private let lock = NSLock()
    private var cache: [String: Look] = [:]
    private var fileLooks: [Look] = []
    /// Files that would not load, with the reason, for the edit panel.
    public private(set) var problems: [String] = []

    public init(folder: URL) {
        self.folder = folder
        reload()
    }

    public var looks: [Look] {
        lock.withLock { Self.builtIn + fileLooks }
    }

    public func look(id: String) -> Look? {
        lock.withLock { Self.builtIn.first { $0.id == id } ?? cache[id] }
    }

    /// Reads the folder again, picking up looks added or removed since.
    public func reload() {
        var loaded: [Look] = []
        var issues: [String] = []
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where url.pathExtension.lowercased() == "cube" {
            do {
                let text = try String(contentsOf: url, encoding: .utf8)
                let parsed = try CubeFile.parse(text)
                let name = parsed.title.flatMap { $0.isEmpty ? nil : $0 } ?? url.deletingPathExtension().lastPathComponent
                loaded.append(Look(id: "file:\(url.lastPathComponent)", name: name, cube: parsed.cube))
            } catch {
                issues.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        lock.withLock {
            fileLooks = loaded
            cache = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
            problems = issues
        }
    }

    // MARK: - Built-in looks
    //
    // Made from formulas, so there is no third-party licence to carry. Another
    // app reading a recipe must use the same formulas for these ids.

    static func luma(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    public static let builtIn: [Look] = [
        Look(id: "builtin:mono", name: "Mono", cube: .generate { c in
            SIMD3(repeating: luma(c))
        }),
        Look(id: "builtin:noir", name: "Noir", cube: .generate { c in
            // Mono with an S-curve for deeper blacks and brighter whites.
            let y = luma(c)
            return SIMD3(repeating: y * y * (3 - 2 * y))
        }),
        Look(id: "builtin:sepia", name: "Sepia", cube: .generate { c in
            let y = luma(c)
            return SIMD3(y * 1.07 + 0.03, y * 0.95 + 0.01, y * 0.75)
        }),
        Look(id: "builtin:warm", name: "Warm", cube: .generate { c in
            SIMD3(c.x * 1.06 + 0.02, c.y * 1.01, c.z * 0.88)
        }),
        Look(id: "builtin:cool", name: "Cool", cube: .generate { c in
            SIMD3(c.x * 0.9, c.y * 1.0, c.z * 1.08 + 0.02)
        }),
        Look(id: "builtin:fade", name: "Fade", cube: .generate { c in
            // Lifted blacks, softer whites, a little less colour.
            let y = luma(c)
            let muted = c * 0.85 + SIMD3(repeating: y * 0.15)
            return muted * 0.82 + SIMD3(repeating: 0.1)
        }),
    ]
}
