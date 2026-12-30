import AppKit

/// A photo ready for the viewer: the original, and what its saved edits make of
/// it, so the original never shows first.
public struct LoadedPhoto: @unchecked Sendable {
    public let original: NSImage
    /// The original's pixels, the right way up; editing starts from these.
    public let originalCG: CGImage?
    /// The edits saved beside the photo, nil for none.
    public let recipe: EditRecipe?
    /// The photo with those edits.
    public let editedCG: CGImage?

    public static func load(_ item: MediaItem, from source: any MediaSource) async throws -> LoadedPhoto {
        // Both at once: over a network each is at least a round trip.
        async let saved: EditRecipe? = (source as? EditRecipeStore)?.loadEditRecipe(for: item)
        let image = try await source.loadImage(for: item)
        // A photo whose edits can't be read is still worth showing.
        var recipe = try? await saved
        if recipe?.isIdentity == true { recipe = nil }
        return await make(image, recipe)
    }

    private static func make(_ image: NSImage, _ recipe: EditRecipe?) async -> LoadedPhoto {
        var cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        if cg == nil, let tiff = image.tiffRepresentation { cg = NSBitmapImageRep(data: tiff)?.cgImage }
        if let raw = cg { cg = MediaClipboard.upright(image, cgImage: raw) ?? raw }
        let pixels = cg
        var edited: CGImage?
        if let recipe, let pixels {
            edited = await Task.detached(priority: .userInitiated) {
                ImageEditingPipeline.render(recipe, source: pixels)
            }.value
        }
        return LoadedPhoto(original: image, originalCG: pixels, recipe: recipe, editedCG: edited)
    }
}
