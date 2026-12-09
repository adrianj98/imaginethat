package edit

// Preset is a one-tap colour correction: a recipe whose light and colour
// sliders undo a common fault.
type Preset struct {
	Name   string `json:"name"`
	Recipe Recipe `json:"recipe"`
}

// presets set sliders from neutral. They are named for the fault, so the one
// to pick is the one that describes the photo.
var presets = []struct {
	name string
	set  func(r *Recipe)
}{
	{"None", func(r *Recipe) {}},
	{"Too yellow", func(r *Recipe) { r.Warmth = -0.5 }},
	{"Too blue", func(r *Recipe) { r.Warmth, r.Vibrance = 0.45, 0.1 }},
	{"Too green", func(r *Recipe) { r.Tint, r.Warmth = 0.35, -0.1 }},
	{"Too pink", func(r *Recipe) { r.Tint = -0.35 }},
	{"Too dark", func(r *Recipe) { r.Exposure, r.Shadows, r.Highlights = 0.8, 0.3, -0.1 }},
	{"Too bright", func(r *Recipe) { r.Exposure, r.Highlights = -0.6, -0.4 }},
	{"Backlit", func(r *Recipe) { r.Exposure, r.Shadows, r.Highlights = 0.3, 0.6, -0.3 }},
	{"Hazy", func(r *Recipe) { r.Contrast, r.Shadows, r.Vibrance = 1.25, -0.2, 0.3 }},
	{"Faded", func(r *Recipe) {
		r.Contrast, r.Saturation, r.Vibrance, r.Warmth, r.Tint = 1.2, 1.15, 0.3, -0.25, -0.1
	}},
	{"Too vivid", func(r *Recipe) { r.Saturation = 0.75 }},
	{"Underwater", func(r *Recipe) { r.Warmth, r.Tint, r.Contrast, r.Vibrance = 0.7, 0.4, 1.15, 0.2 }},
}

// Presets returns each preset applied to r: its light and colour sliders are
// replaced; detail, look, rotation and crop stay.
func Presets(r Recipe) []Preset {
	n := NewRecipe()
	r.Exposure, r.Brightness, r.Contrast = n.Exposure, n.Brightness, n.Contrast
	r.Saturation, r.Vibrance, r.Warmth, r.Tint = n.Saturation, n.Vibrance, n.Warmth, n.Tint
	r.Highlights, r.Shadows = n.Highlights, n.Shadows
	out := make([]Preset, len(presets))
	for i, p := range presets {
		out[i] = Preset{p.name, r}
		p.set(&out[i].Recipe)
	}
	return out
}
