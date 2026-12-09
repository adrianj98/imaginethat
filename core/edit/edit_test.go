package edit

import (
	"bytes"
	"fmt"
	"image"
	"image/color"
	"math"
	"math/rand"
	"strings"
	"testing"
)

func noise(w, h int) *image.NRGBA {
	m := image.NewNRGBA(image.Rect(0, 0, w, h))
	rand.New(rand.NewSource(1)).Read(m.Pix)
	return m
}

func flat(w, h int, c color.NRGBA) *image.NRGBA {
	m := image.NewNRGBA(image.Rect(0, 0, w, h))
	for i := 0; i < len(m.Pix); i += 4 {
		copy(m.Pix[i:], []byte{c.R, c.G, c.B, c.A})
	}
	return m
}

func with(f func(*Recipe)) Recipe {
	r := NewRecipe()
	f(&r)
	return r
}

func TestParseRecipe(t *testing.T) {
	r, err := ParseRecipe([]byte(`{"exposure":9,"look":"builtin:mono","rotation":-90,"crop":[[0.1,0.2],[0.5,0.6]],"future":1}`))
	if err != nil {
		t.Fatal(err)
	}
	if r.Exposure != 2 || r.Contrast != 1 || r.LookAmount != 1 || *r.Look != "builtin:mono" || r.Rotation != 270 ||
		*r.Crop != [2][2]float64{{0.1, 0.2}, {0.5, 0.6}} {
		t.Errorf("got %+v", r)
	}
	for _, bad := range []string{`{"rotation":45}`, `nope`} {
		if _, err := ParseRecipe([]byte(bad)); err == nil {
			t.Errorf("%s: no error", bad)
		}
	}
}

func TestUneditedPhotoIsUnchanged(t *testing.T) {
	src := noise(37, 23)
	if got := Render(src, NewRecipe(), Options{}); !bytes.Equal(got.Pix, src.Pix) {
		t.Error("an empty recipe changed the photo")
	}
	// Through the colour table too: a look at full strength that does nothing.
	same := generateCube(33, func(c rgb) rgb { return c })
	if got := Render(src, NewRecipe(), Options{Look: same}); !bytes.Equal(got.Pix, src.Pix) {
		t.Error("an identity look changed the photo")
	}
}

func TestSliderDirections(t *testing.T) {
	at := func(c color.NRGBA, f func(*Recipe)) color.NRGBA {
		return Render(flat(1, 1, c), with(f), Options{}).NRGBAAt(0, 0)
	}
	lum := func(c color.NRGBA) float32 { return luma(rgb{float32(c.R), float32(c.G), float32(c.B)}) }
	grey, dark, light := color.NRGBA{128, 128, 128, 200}, color.NRGBA{60, 60, 60, 255}, color.NRGBA{195, 195, 195, 255}
	muted := color.NRGBA{140, 120, 110, 255}
	spread := func(c color.NRGBA) int { return int(c.R) - int(c.B) }

	// One stop is twice the light.
	if got := at(grey, func(r *Recipe) { r.Exposure = 1 }); got != (color.NRGBA{176, 176, 176, 200}) {
		t.Errorf("exposure +1 on mid grey: %v", got)
	}
	if c := at(grey, func(r *Recipe) { r.Warmth = 0.5 }); c.R <= c.B || math.Abs(float64(lum(c)-128)) > 6 {
		t.Errorf("warmth: %v", c)
	}
	if c := at(grey, func(r *Recipe) { r.Tint = 0.5 }); c.G >= c.R {
		t.Errorf("tint: %v", c)
	}
	for _, v := range []float64{-1, 1} {
		up := v > 0
		if c := at(dark, func(r *Recipe) { r.Shadows = v }); (c.R > dark.R) != up {
			t.Errorf("shadows %v: %v", v, c)
		}
		if c := at(light, func(r *Recipe) { r.Highlights = v }); (c.R > light.R) != up {
			t.Errorf("highlights %v: %v", v, c)
		}
		if c := at(muted, func(r *Recipe) { r.Vibrance = v }); (spread(c) > spread(muted)) != up {
			t.Errorf("vibrance %v: %v", v, c)
		}
		if c := at(light, func(r *Recipe) { r.Contrast = 1 + v/2 }); (c.R > light.R) != up {
			t.Errorf("contrast %v: %v", v, c)
		}
		if c := at(grey, func(r *Recipe) { r.Brightness = v / 4 }); (c.R > grey.R) != up {
			t.Errorf("brightness %v: %v", v, c)
		}
	}
	if c := at(muted, func(r *Recipe) { r.Saturation = 0 }); c.R != c.G || c.G != c.B {
		t.Errorf("saturation 0 isn't grey: %v", c)
	}
}

func TestToneCurveNeverFalls(t *testing.T) {
	for _, s := range []float64{-1, 0, 1} {
		for _, hi := range []float64{-1, 0, 1} {
			c := newToneCurve(s, hi)
			last := -1.0
			for x := 0.0; x <= 1.5; x += 0.001 {
				if y := c.at(x); y < last {
					t.Fatalf("shadows %v highlights %v falls at %v", s, hi, x)
				} else {
					last = y
				}
			}
		}
	}
}

// The table must look the same as working out every pixel.
func TestTableMatchesFormula(t *testing.T) {
	rng := rand.New(rand.NewSource(2))
	for name, r := range map[string]Recipe{
		"typical": with(func(r *Recipe) {
			r.Exposure, r.Warmth, r.Shadows, r.Contrast, r.Vibrance = 0.5, 0.3, 0.4, 1.15, 0.3
		}),
		"strong": with(func(r *Recipe) {
			r.Exposure, r.Warmth, r.Shadows, r.Highlights, r.Contrast, r.Vibrance = 1.5, 0.8, 0.8, -0.8, 1.4, 0.8
		}),
	} {
		f, table := r.colorFunc(nil), r.bake(nil)
		var worst, sum float64
		const n = 200000
		for range n {
			c := rgb{float32(rng.Intn(256)) / 255, float32(rng.Intn(256)) / 255, float32(rng.Intn(256)) / 255}
			a, b := clamp01(f(c)), clamp01(table.at(c))
			for i := range a {
				d := math.Abs(float64(a[i]-b[i])) * 255
				worst, sum = max(worst, d), sum+d
			}
		}
		t.Logf("%s: worst %.2f, mean %.3f of 255", name, worst, sum/(3*n))
		if worst > 4 || sum/(3*n) > 0.25 {
			t.Errorf("%s: table is off by up to %.2f, mean %.3f", name, worst, sum/(3*n))
		}
	}
}

func TestGeometry(t *testing.T) {
	src := noise(8, 5)
	for _, rot := range []int{0, 90, 180, 270} {
		for _, crop := range []*[2][2]float64{nil, {{0.2, 0.4}, {0.6, 0.4}}, {{0.5, 0}, {9, 9}}, {{0.5, 0.5}, {0, 0}}} {
			// Plain copy and the colour path place pixels separately.
			for _, look := range []*Cube{nil, generateCube(2, func(c rgb) rgb { return c })} {
				// The slow, obvious way: rotate by quarter turns, then cut.
				want := src
				for range rot / 90 {
					w, h := want.Rect.Dx(), want.Rect.Dy()
					n := image.NewNRGBA(image.Rect(0, 0, h, w))
					for y := range h {
						for x := range w {
							n.SetNRGBA(h-1-y, x, want.NRGBAAt(x, y))
						}
					}
					want = n
				}
				cut := want.Rect
				if crop != nil && crop[1][0] > 0 {
					w, h := float64(cut.Dx()), float64(cut.Dy())
					cut = image.Rect(int(crop[0][0]*w+1e-6), int(crop[0][1]*h+1e-6),
						int(math.Ceil((crop[0][0]+crop[1][0])*w-1e-6)), int(math.Ceil((crop[0][1]+crop[1][1])*h-1e-6))).Intersect(cut)
				}
				got := Render(src, with(func(r *Recipe) { r.Rotation, r.Crop = rot, crop }), Options{Look: look})
				if got.Rect.Size() != cut.Size() {
					t.Fatalf("rotation %d crop %v: size %v, want %v", rot, crop, got.Rect.Size(), cut.Size())
				}
				for y := range cut.Dy() {
					for x := range cut.Dx() {
						if got.NRGBAAt(x, y) != want.NRGBAAt(cut.Min.X+x, cut.Min.Y+y) {
							t.Fatalf("rotation %d crop %v: wrong pixel at %d,%d", rot, crop, x, y)
						}
					}
				}
			}
		}
	}
	full := Render(src, with(func(r *Recipe) { r.Crop = &[2][2]float64{{0, 0}, {0.5, 0.5}} }), Options{SkipCrop: true})
	if full.Rect != src.Rect {
		t.Errorf("SkipCrop: %v", full.Rect)
	}
}

// Detail belongs to the whole photo, so cropping mustn't change the pixels
// kept; nor may the split between cores, or where src sits in a larger image.
func TestDetailIsSeamless(t *testing.T) {
	src := noise(64, 48)
	r := with(func(r *Recipe) { r.Sharpness, r.Vignette, r.Exposure = 0.6, 0.7, 0.3 })
	whole := Render(src, r, Options{})
	r.Crop = &[2][2]float64{{0.25, 0.25}, {0.5, 0.5}}
	cut := Render(src, r, Options{})
	for y := range 24 {
		for x := range 32 {
			if cut.NRGBAAt(x, y) != whole.NRGBAAt(x+16, y+12) {
				t.Fatalf("crop changed pixel %d,%d", x, y)
			}
		}
	}

	big := image.NewNRGBA(image.Rect(0, 0, 80, 60))
	sub := big.SubImage(image.Rect(10, 7, 74, 55)).(*image.NRGBA)
	for y := range 48 {
		copy(sub.Pix[y*sub.Stride:], src.Pix[y*src.Stride:(y+1)*src.Stride])
	}
	r.Crop = nil
	if !bytes.Equal(Render(sub, r, Options{}).Pix, whole.Pix) {
		t.Error("part of a larger image renders differently")
	}
}

func TestSharpenAndVignette(t *testing.T) {
	// Sharpening leaves a flat area alone and widens an edge's contrast.
	edge := flat(10, 4, color.NRGBA{100, 100, 100, 255})
	for y := range 4 {
		for x := 5; x < 10; x++ {
			edge.SetNRGBA(x, y, color.NRGBA{150, 150, 150, 255})
		}
	}
	s := Render(edge, with(func(r *Recipe) { r.Sharpness = 0.5 }), Options{})
	if s.NRGBAAt(0, 0).R != 100 || s.NRGBAAt(4, 1).R >= 100 || s.NRGBAAt(5, 1).R <= 150 {
		t.Errorf("sharpen: %v %v %v", s.NRGBAAt(0, 0), s.NRGBAAt(4, 1), s.NRGBAAt(5, 1))
	}
	v := Render(flat(41, 31, color.NRGBA{200, 200, 200, 255}), with(func(r *Recipe) { r.Vignette = 1 }), Options{})
	if v.NRGBAAt(20, 15).R != 200 || v.NRGBAAt(0, 0).R != 40 || v.NRGBAAt(0, 0) != v.NRGBAAt(40, 30) {
		t.Errorf("vignette: centre %v corners %v %v", v.NRGBAAt(20, 15), v.NRGBAAt(0, 0), v.NRGBAAt(40, 30))
	}
}

func TestLooks(t *testing.T) {
	for _, id := range []string{"mono", "noir", "sepia", "warm", "cool", "fade"} {
		if BuiltInLook("builtin:"+id) == nil {
			t.Errorf("no look %s", id)
		}
	}
	if BuiltInLook("file:x.cube") != nil {
		t.Error("made up a look")
	}
	src := flat(1, 1, color.NRGBA{200, 100, 50, 255})
	mono := BuiltInLook("builtin:mono")
	if c := Render(src, NewRecipe(), Options{Look: mono}).NRGBAAt(0, 0); c.R != c.G || c.G != c.B {
		t.Errorf("mono: %v", c)
	}
	half := Render(src, with(func(r *Recipe) { r.LookAmount = 0.5 }), Options{Look: mono}).NRGBAAt(0, 0)
	if half.R <= 118 || half.R >= 200 {
		t.Errorf("half mono: %v", half)
	}
	if c := Render(src, with(func(r *Recipe) { r.LookAmount = 0 }), Options{Look: mono}).NRGBAAt(0, 0); c != src.NRGBAAt(0, 0) {
		t.Errorf("no mono: %v", c)
	}
}

func TestParseCube(t *testing.T) {
	// Swaps red and blue.
	var b strings.Builder
	b.WriteString("# hi\r\nTITLE \"Swap\"\r\nLUT_3D_SIZE 2\r\nDOMAIN_MIN 0 0 0\r\nDOMAIN_MAX 1.0 1.0 1.0\r\n")
	for i := range 8 {
		fmt.Fprintf(&b, "%d %d %d\r\n", i>>2&1, i>>1&1, i&1)
	}
	c, err := ParseCube(strings.NewReader(b.String()))
	if err != nil {
		t.Fatal(err)
	}
	if got := Render(flat(1, 1, color.NRGBA{200, 100, 50, 255}), NewRecipe(), Options{Look: c}).NRGBAAt(0, 0); got != (color.NRGBA{50, 100, 200, 255}) {
		t.Errorf("got %v", got)
	}
	for _, bad := range []string{"", "0 0 0", "LUT_1D_SIZE 2", "LUT_3D_SIZE 65", "LUT_3D_SIZE 2\n0 0", "LUT_3D_SIZE 2\n0 0 NaN",
		"LUT_3D_SIZE 2\n0 0 0", b.String() + "0 0 0\n", "DOMAIN_MAX 2 2 2\n" + b.String()} {
		if _, err := ParseCube(strings.NewReader(bad)); err == nil {
			t.Errorf("no error for %.30q", bad)
		}
	}
}

func BenchmarkRender(b *testing.B) {
	r := with(func(r *Recipe) {
		r.Exposure, r.Warmth, r.Shadows, r.Contrast, r.Vibrance = 0.5, 0.3, 0.4, 1.15, 0.3
	})
	all := r
	all.Sharpness, all.Vignette, all.Rotation = 0.5, 0.5, 90
	for _, s := range []image.Point{{2400, 1600}, {6000, 4000}} {
		src := noise(s.X, s.Y)
		b.Run(fmt.Sprintf("colour/%dMP", s.X*s.Y/1e6), func(b *testing.B) {
			for b.Loop() {
				Render(src, r, Options{})
			}
		})
		b.Run(fmt.Sprintf("everything/%dMP", s.X*s.Y/1e6), func(b *testing.B) {
			for b.Loop() {
				Render(src, all, Options{})
			}
		})
	}
}
