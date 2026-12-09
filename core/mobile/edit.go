package mobile

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/jpeg"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/adrianm/imagethat/core/edit"
)

// Editor holds one upright photo's pixels in memory and renders edit recipes
// on it. Fill it with SetRows; pixels travel in strips of rows, so the host
// never needs the whole photo in one array.
type Editor struct {
	mu     sync.Mutex
	src    *image.NRGBA
	lookID string
	look   *edit.Cube
}

// NewEditor makes an editor for a photo of this size.
func NewEditor(width, height int) (*Editor, error) {
	const limit = 100_000_000
	if width <= 0 || height <= 0 || width > limit/height {
		return nil, fmt.Errorf("cannot edit a photo of %d × %d", width, height)
	}
	return &Editor{src: image.NewNRGBA(image.Rect(0, 0, width, height))}, nil
}

// SetRows copies rows of sRGB RGBA pixels, alpha not premultiplied, in from
// row y on.
func (e *Editor) SetRows(y int, rgba []byte) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.src == nil {
		return errClosedEditor
	}
	if y < 0 || y >= e.src.Rect.Dy() || len(rgba)%e.src.Stride != 0 || len(rgba) > len(e.src.Pix)-y*e.src.Stride {
		return errors.New("rows outside the photo")
	}
	copy(e.src.Pix[y*e.src.Stride:], rgba)
	return nil
}

var errClosedEditor = errors.New("the editor is closed")

// render is called with mu held.
func (e *Editor) render(recipeJSON string, skipCrop bool) (*image.NRGBA, error) {
	if e.src == nil {
		return nil, errClosedEditor
	}
	r, err := edit.ParseRecipe([]byte(recipeJSON))
	if err != nil {
		return nil, err
	}
	id := ""
	if r.Look != nil {
		id = *r.Look
	}
	// One that wasn't there may have been added since.
	if id != e.lookID || e.look == nil {
		e.lookID, e.look = id, findLook(id)
	}
	return edit.Render(e.src, r, edit.Options{Look: e.look, SkipCrop: skipCrop}), nil
}

var looksDir atomic.Pointer[string]

// SetLooksDir says where the user's .cube looks are kept.
func SetLooksDir(dir string) { looksDir.Store(&dir) }

// CheckLook fails when data isn't a .cube look that can be used.
func CheckLook(data []byte) error {
	_, err := edit.ParseCube(bytes.NewReader(data))
	return err
}

// findLook returns the look with a recipe's id, or nil. A "file:" id comes
// from a file anyone may have written, so it names only a file in looksDir.
func findLook(id string) *edit.Cube {
	name, ok := strings.CutPrefix(id, "file:")
	if !ok {
		return edit.BuiltInLook(id)
	}
	dir := looksDir.Load()
	if dir == nil || name != filepath.Base(name) || !strings.EqualFold(filepath.Ext(name), ".cube") {
		return nil
	}
	f, err := os.Open(filepath.Join(*dir, name))
	if err != nil {
		return nil
	}
	defer f.Close()
	c, err := edit.ParseCube(f)
	if err != nil {
		return nil
	}
	return c
}

// EditPresets returns every colour-correction preset applied to a recipe, as
// JSON: [{"name": ..., "recipe": ...}].
func EditPresets(recipeJSON string) (string, error) {
	r, err := edit.ParseRecipe([]byte(recipeJSON))
	if err != nil {
		return "", err
	}
	b, err := json.Marshal(edit.Presets(r))
	return string(b), err
}

// Render draws the photo with a recipe, for the screen. skipCrop shows all of
// it, for a crop editor.
func (e *Editor) Render(recipeJSON string, skipCrop bool) (*Picture, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	m, err := e.render(recipeJSON, skipCrop)
	if err != nil {
		return nil, err
	}
	// Android draws premultiplied pixels.
	for i := 0; i < len(m.Pix); i += 4 {
		if a := uint32(m.Pix[i+3]); a != 255 {
			for k := range 3 {
				m.Pix[i+k] = uint8((uint32(m.Pix[i+k])*a + 127) / 255)
			}
		}
	}
	return &Picture{m: m}, nil
}

// Export encodes the edited photo as "jpeg" or "png". A JPEG keeps the Exif
// details (date, place, camera) of original, the photo's file, if it has any.
func (e *Editor) Export(recipeJSON, format string, original []byte) ([]byte, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	m, err := e.render(recipeJSON, false)
	if err != nil {
		return nil, err
	}
	var out bytes.Buffer
	switch strings.ToLower(format) {
	case "png":
		if err := png.Encode(&out, m); err != nil {
			return nil, err
		}
		return out.Bytes(), nil
	case "jpeg":
		// The same bytes as RGBA: the encoder is much faster with it, and
		// JPEG has no alpha.
		rgba := &image.RGBA{Pix: m.Pix, Stride: m.Stride, Rect: m.Rect}
		if err := jpeg.Encode(&out, rgba, &jpeg.Options{Quality: 92}); err != nil {
			return nil, err
		}
		return edit.CarryExif(out.Bytes(), original), nil
	}
	return nil, fmt.Errorf("cannot save as %q", format)
}

// Auto returns the recipe with its light and colour sliders set to suit the
// photo, or "" when the photo needs nothing.
func (e *Editor) Auto(recipeJSON string) (string, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.src == nil {
		return "", errClosedEditor
	}
	r, err := edit.ParseRecipe([]byte(recipeJSON))
	if err != nil {
		return "", err
	}
	r, ok := edit.Auto(e.src, r)
	if !ok {
		return "", nil
	}
	b, err := json.Marshal(r)
	return string(b), err
}

// Close frees the photo's pixels, wiping them.
func (e *Editor) Close() {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.src != nil {
		clear(e.src.Pix)
		e.src = nil
	}
}

// Picture is a rendered photo: premultiplied RGBA.
type Picture struct{ m *image.NRGBA }

func (p *Picture) Width() int  { return p.m.Rect.Dx() }
func (p *Picture) Height() int { return p.m.Rect.Dy() }

// Rows returns up to n rows from row y on; none past the end.
func (p *Picture) Rows(y, n int) []byte {
	h := p.Height()
	if y < 0 || y >= h || n <= 0 {
		return nil
	}
	return p.m.Pix[y*p.m.Stride : min(y+min(n, h), h)*p.m.Stride]
}
