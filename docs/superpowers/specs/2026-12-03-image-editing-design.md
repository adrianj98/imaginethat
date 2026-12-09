# Image editing: recipes and looks

Mac first, then Android. No editing on the web for now.

## Choices

- **The Go engine (`core/edit`) renders edits** on the Mac and Android alike, so a photo looks the same on both. Each app only has the UI.
- **Looks are 3D colour lookup tables.** Adding a `.cube` file to `~/.imagethat/looks` adds a look; no code changes. Six looks are built in, made from formulas (`LookLibrary.builtIn`), so they carry no third-party licence.
- **Edits are saved as a recipe beside the original**, which stays untouched. The user can still write the edits into the original (Replace) or save an edited copy (Save Copy).
- **Colorization (DDColor, on the device, downloaded on first use) comes next.** G'MIC is deferred: its licence is fine only when built without FFTW (GPL) and curl, and it is CPU-only.

## The recipe file

`.<photo name>.edit.json` beside the photo, written through the source, so it is encrypted in a vault. Every listing already hides dotfiles: the Mac sources, `core/vault` (Android, the web server).

```json
{
  "version": 1,
  "exposure": 0.5, "brightness": 0, "contrast": 1, "saturation": 1,
  "vibrance": 0, "warmth": 0, "tint": 0, "highlights": 0, "shadows": 0,
  "sharpness": 0, "vignette": 0,
  "look": "builtin:mono", "lookAmount": 1,
  "rotation": 90,
  "crop": [[0.1, 0.2], [0.5, 0.6]]
}
```

- Ranges and meanings are in `ImageThat/Models/EditRecipe.swift`. A missing key takes its default, and an unknown key is ignored, so a newer or simpler writer still reads.
- `crop` is Swift's `CGRect` coding, `[[x, y], [width, height]]`. It holds fractions of the *rotated* photo, with the origin at the top left.
- `look` is `builtin:<key>` or `file:<file name in the looks folder>`. A look that isn't installed is skipped; the rest of the recipe still applies.
- Saving a recipe that changes nothing deletes the file. Moving or deleting the photo in the app moves or deletes it too. Copies made with the Go copy engine don't carry it yet.

## Render order

This order is part of the format, as `core/edit` applies them (formulas in `color.go` and `render.go`):

1. exposure (stops)
2. warmth/tint (gains on linear light)
3. highlights/shadows as a tone curve through (0,0) (0.25, 0.25+0.2·shadows) (0.5,0.5) (0.75, 0.75+0.2·highlights) (1,1)
4. brightness/contrast/saturation 
5. vibrance
6. look, mixed with the photo by `lookAmount`
7. sharpen
8. vignette
9. rotate clockwise
10. crop

## Not done yet

- Thumbnails in the browser still show the original.
- HaldCLUT `.png` looks; only `.cube` is read.
- Colorization.
- `.cube` looks on Android.
