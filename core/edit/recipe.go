// Package edit renders photo edits: light, colour, looks, detail and geometry.
//
// It works on upright sRGB pixels in memory and never touches the disk; the
// host app decodes the photo and shows or saves the result.
//
// The contrast, brightness, saturation, sharpen and vignette formulas, and
// scaling a pixel by its luminance for highlights and shadows, are adapted from
// GPUImage (BSD-3-Clause, see LICENSE-GPUImage.txt).
package edit

import (
	"encoding/json"
	"fmt"
)

// Recipe is the edits made to one photo, in the JSON format the Mac app saves
// beside it (ImageThat/Models/EditRecipe.swift). The zero value is not an
// unedited photo; use NewRecipe.
type Recipe struct {
	Version    int     `json:"version"`
	Exposure   float64 `json:"exposure"`   // stops, -2…2
	Brightness float64 `json:"brightness"` // -1…1
	Contrast   float64 `json:"contrast"`   // 0…2, 1 = unchanged
	Saturation float64 `json:"saturation"` // 0…2, 1 = unchanged
	Vibrance   float64 `json:"vibrance"`   // -1…1
	Warmth     float64 `json:"warmth"`     // -1…1, cooler to warmer
	Tint       float64 `json:"tint"`       // -1…1, greener to more magenta
	Highlights float64 `json:"highlights"` // -1…1
	Shadows    float64 `json:"shadows"`    // -1…1
	Sharpness  float64 `json:"sharpness"`  // 0…1
	Vignette   float64 `json:"vignette"`   // 0…1
	Look       *string `json:"look,omitempty"`
	LookAmount float64 `json:"lookAmount"` // 0…1
	Rotation   int     `json:"rotation"`   // clockwise: 0, 90, 180 or 270
	// Crop is [[x, y], [width, height]] as fractions of the rotated photo,
	// origin at the top left; nil = no crop.
	Crop *[2][2]float64 `json:"crop,omitempty"`
}

// NewRecipe returns the recipe that leaves a photo unchanged.
func NewRecipe() Recipe {
	return Recipe{Version: 1, Contrast: 1, Saturation: 1, LookAmount: 1}
}

// ParseRecipe reads a saved recipe. Missing keys take their default, unknown
// ones are ignored, and out-of-range values are brought into range.
func ParseRecipe(data []byte) (Recipe, error) {
	r := NewRecipe()
	if err := json.Unmarshal(data, &r); err != nil {
		return Recipe{}, fmt.Errorf("edit recipe: %w", err)
	}
	if r.Rotation%90 != 0 {
		return Recipe{}, fmt.Errorf("edit recipe: rotation %d is not a quarter turn", r.Rotation)
	}
	return r.clamped(), nil
}

func (r Recipe) clamped() Recipe {
	unit := func(v *float64, lo, hi float64) { *v = min(max(*v, lo), hi) }
	unit(&r.Exposure, -2, 2)
	unit(&r.Contrast, 0, 2)
	unit(&r.Saturation, 0, 2)
	for _, v := range []*float64{&r.Brightness, &r.Vibrance, &r.Warmth, &r.Tint, &r.Highlights, &r.Shadows} {
		unit(v, -1, 1)
	}
	for _, v := range []*float64{&r.Sharpness, &r.Vignette, &r.LookAmount} {
		unit(v, 0, 1)
	}
	r.Rotation = (r.Rotation%360 + 360) % 360
	return r
}
