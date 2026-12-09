import Foundation

/// The user's own colour presets, kept in `~/.imagethat/presets.json`. They are
/// slider settings only, nothing from a photo.
@MainActor
public final class PresetLibrary: ObservableObject {
    public static let shared = PresetLibrary(file: AppPaths.presetsFile)

    @Published public private(set) var presets: [EditPreset] = []
    /// Why presets can't be read or saved, for the edit panel.
    @Published public private(set) var problem: String?
    private let file: URL
    /// The file is there but unreadable; saving would lose what is in it.
    private var isUnreadable = false

    public init(file: URL) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            presets = try JSONDecoder().decode([EditPreset].self, from: Data(contentsOf: file))
        } catch {
            isUnreadable = true
            problem = "Your presets couldn't be read from \(file.path)."
        }
    }

    /// Keeps `recipe`'s light, colour and look under `name`, replacing a preset
    /// of that name.
    public func save(_ name: String, _ recipe: EditRecipe) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let preset = EditPreset(name: name, recipe: EditRecipe().withColor(of: recipe))
        var list = presets
        if let i = list.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) {
            list[i] = preset
        } else {
            list.append(preset)
        }
        write(list)
    }

    public func delete(_ preset: EditPreset) {
        write(presets.filter { $0.name != preset.name })
    }

    private func write(_ list: [EditPreset]) {
        guard !isUnreadable else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(list).write(to: file, options: .atomic)
            presets = list
            problem = nil
        } catch {
            problem = "Couldn't save your presets: \(error.localizedDescription)"
        }
    }
}
