package edit

import "math"

func luma(c rgb) float32 { return 0.2126*c[0] + 0.7152*c[1] + 0.0722*c[2] }

func clamp01(c rgb) rgb {
	for i, v := range c {
		c[i] = min(max(v, 0), 1)
	}
	return c
}

func toLinear(v float64) float64 {
	if v <= 0.04045 {
		return v / 12.92
	}
	return math.Pow((v+0.055)/1.055, 2.4)
}

func fromLinear(v float64) float64 {
	if v <= 0.0031308 {
		return v * 12.92
	}
	return 1.055*math.Pow(v, 1/2.4) - 0.055
}

// toneCurve is a smooth, never-falling curve through (0,0) (¼, ¼+0.2·shadows)
// (½,½) (¾, ¾+0.2·highlights) (1,1), carrying on straight above 1.
type toneCurve struct{ y, slope [5]float64 }

func newToneCurve(shadows, highlights float64) toneCurve {
	t := toneCurve{y: [5]float64{0, 0.25 + 0.2*shadows, 0.5, 0.75 + 0.2*highlights, 1}}
	var d [4]float64
	for i := range d {
		d[i] = (t.y[i+1] - t.y[i]) * 4
	}
	// Harmonic-mean slopes can't overshoot (Fritsch–Butland).
	t.slope[0], t.slope[4] = d[0], d[3]
	for i := 1; i < 4; i++ {
		t.slope[i] = 2 * d[i-1] * d[i] / (d[i-1] + d[i])
	}
	return t
}

func (t toneCurve) at(x float64) float64 {
	if x >= 1 {
		return 1 + (x-1)*t.slope[4]
	}
	i := min(int(x*4), 3)
	u := x*4 - float64(i)
	u2, u3 := u*u, u*u*u
	return (2*u3-3*u2+1)*t.y[i] + (u3-2*u2+u)*t.slope[i]/4 +
		(3*u2-2*u3)*t.y[i+1] + (u3-u2)*t.slope[i+1]/4
}

func (r Recipe) changesColor(look *Cube) bool {
	return r.Exposure != 0 || r.Warmth != 0 || r.Tint != 0 || r.Highlights != 0 || r.Shadows != 0 ||
		r.Brightness != 0 || r.Contrast != 1 || r.Saturation != 1 || r.Vibrance != 0 ||
		(look != nil && r.LookAmount > 0)
}

// colorFunc is the recipe's light and colour steps as one function of an sRGB
// colour. The result may lie outside 0…1. The order is part of the format.
func (r Recipe) colorFunc(look *Cube) func(rgb) rgb {
	light, rest := r.lightFunc(), r.restFunc(look)
	return func(c rgb) rgb {
		if light != nil {
			for i := range c {
				c[i] = light(i, c[i])
			}
		}
		return rest(c)
	}
}

// lightFunc is exposure and white balance, which treat each channel on its
// own; nil when they change nothing.
func (r Recipe) lightFunc() func(channel int, v float32) float32 {
	if r.Exposure == 0 && r.Warmth == 0 && r.Tint == 0 {
		return nil
	}
	// Exposure and white balance are gains on linear light, as in a camera.
	// White balance keeps a grey's luminance.
	gain := [3]float64{math.Exp2(0.4 * r.Warmth), math.Exp2(-0.6 * r.Tint), math.Exp2(-0.4 * r.Warmth)}
	norm := math.Exp2(r.Exposure) / (0.2126*gain[0] + 0.7152*gain[1] + 0.0722*gain[2])
	return func(i int, v float32) float32 {
		return float32(fromLinear(toLinear(float64(v)) * gain[i] * norm))
	}
}

// restFunc is every colour step after lightFunc.
func (r Recipe) restFunc(look *Cube) func(rgb) rgb {
	curve := newToneCurve(r.Shadows, r.Highlights)
	toned := r.Shadows != 0 || r.Highlights != 0
	contrast, brightness := float32(r.Contrast), float32(r.Brightness)
	saturation, vibrance, amount := float32(r.Saturation), float32(r.Vibrance), float32(r.LookAmount)

	return func(c rgb) rgb {
		if y := float64(luma(c)); toned && y > 0 {
			// Scaling the pixel, rather than each channel, keeps its hue.
			k := float32(curve.at(y) / y)
			for i := range c {
				c[i] *= k
			}
		}
		for i := range c {
			c[i] = (c[i]-0.5)*contrast + 0.5 + brightness
		}
		y := luma(c)
		for i := range c {
			c[i] = y + (c[i]-y)*saturation
		}
		if vibrance != 0 {
			// Muted colours move most, vivid ones hardly at all.
			vivid := min(max(c[0], c[1], c[2])-min(c[0], c[1], c[2]), 1)
			k := 1 + vibrance*(1-vivid)
			if vibrance > 0 {
				k = 1 + 0.6*vibrance*(1-vivid) // at full strength, skin turned orange
			}
			for i := range c {
				c[i] = y + (c[i]-y)*k
			}
		}
		if look != nil && amount > 0 {
			c = clamp01(c)
			l := look.at(c)
			for i := range c {
				c[i] += (l[i] - c[i]) * amount
			}
		}
		return c
	}
}

// bake turns the colour steps into one table, so a photo costs one lookup per
// pixel however many sliders moved. Its entries aren't clamped: clamping after
// the lookup keeps the edge of blown highlights sharp.
func (r Recipe) bake(look *Cube) *Cube {
	const size = 65
	// The slow part (powers) is per channel, so it needs 3×65 values, not 65³.
	var axis [3][size]float32
	light := r.lightFunc()
	for ch := range axis {
		for i := range size {
			axis[ch][i] = float32(i) / (size - 1)
			if light != nil {
				axis[ch][i] = light(ch, axis[ch][i])
			}
		}
	}
	rest := r.restFunc(look)
	c := &Cube{size: size, entries: make([]rgb, size*size*size)}
	parallel(size, func(from, to int) {
		for b := from; b < to; b++ {
			i := b * size * size
			for g := range size {
				for r := range size {
					c.entries[i] = rest(rgb{axis[0][r], axis[1][g], axis[2][b]})
					i++
				}
			}
		}
	})
	return c
}
