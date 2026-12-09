package edit

import (
	"image"
	"math"
	"slices"
)

// Auto returns current with its light and colour sliders set to suit src, and
// false when src needs nothing. Rotation, crop, look, sharpness and vignette
// stay. It is deliberately gentle: it lifts dark photos, widens flat ones and
// adds colour to muted ones, but doesn't guess at colour casts or darken a
// bright photo, which went wrong as often as right on the Mac's Auto.
func Auto(src *image.NRGBA, current Recipe) (Recipe, bool) {
	r := current
	base := NewRecipe()
	r.Exposure, r.Brightness, r.Contrast, r.Saturation, r.Vibrance = 0, 0, base.Contrast, base.Saturation, 0
	r.Warmth, r.Tint, r.Highlights, r.Shadows = 0, 0, 0, 0

	// About 20 000 pixels, spread evenly, say enough.
	w, h := src.Rect.Dx(), src.Rect.Dy()
	step := max(int(math.Sqrt(float64(w*h)/20000)), 1)
	var lumas []float64
	var colour float64
	for y := 0; y < h; y += step {
		for x := 0; x < w; x += step {
			p := src.Pix[y*src.Stride+x*4:]
			if p[3] < 128 {
				continue
			}
			c := rgb{float32(p[0]) / 255, float32(p[1]) / 255, float32(p[2]) / 255}
			lumas = append(lumas, float64(luma(c)))
			colour += float64(max(c[0], c[1], c[2]) - min(c[0], c[1], c[2]))
		}
	}
	if len(lumas) == 0 {
		return current, false
	}
	colour /= float64(len(lumas))
	slices.Sort(lumas)
	at := func(p float64) float64 { return lumas[int(p*float64(len(lumas)-1))] }
	black, mid, white := at(0.02), at(0.5), at(0.98)
	if white-black < 0.02 {
		return current, false // a blank picture
	}

	point := func(v float64) float64 { return math.Round(v*100) / 100 }
	const wantMid, wantWhite = 0.42, 0.95
	if mid < wantMid {
		// Part of the way to a normal midtone, and never so far that much
		// more than the brightest few per cent would blow out.
		goal := mid + 0.6*(wantMid-mid)
		stops := math.Log2(toLinear(goal) / max(toLinear(mid), 0.002))
		room := math.Log2(toLinear(wantWhite) / max(toLinear(white), 0.002))
		r.Exposure = point(min(max(min(stops, room), 0), 1.5))
		// What exposure had no room for, the shadows can take.
		r.Shadows = point(min(max((stops-r.Exposure)*0.3, 0), 0.4))
	}
	if spread := white - black; spread < 0.7 && mid > 0.25 {
		r.Contrast = point(1 + min((0.7-spread)*0.5, 0.2))
	}
	if colour > 0.02 && colour < 0.2 { // not black and white, not already vivid
		r.Vibrance = point((0.2 - colour) * 1.5)
	}
	return r, r.changesColor(nil)
}
