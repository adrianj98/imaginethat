package edit

import (
	"image"
	"math"
	"runtime"
	"sync"
)

// Options changes how Render draws.
type Options struct {
	// Look is the recipe's look, already loaded; nil skips it, so a look that
	// isn't installed leaves the other edits working.
	Look *Cube
	// SkipCrop draws the whole rotated photo, for a crop editor.
	SkipCrop bool
}

// Render returns src with the recipe applied. src is upright sRGB and isn't
// changed. Everything is done in one pass and rounded to 8 bits once.
func Render(src *image.NRGBA, r Recipe, opt Options) *image.NRGBA {
	r = r.clamped()
	w, h := src.Rect.Dx(), src.Rect.Dy()
	if w == 0 || h == 0 {
		return image.NewNRGBA(image.Rectangle{})
	}
	g := newGeometry(w, h, r, opt.SkipCrop)
	dst := image.NewNRGBA(image.Rect(0, 0, g.out.Dx(), g.out.Dy()))

	var table *Cube
	if r.changesColor(opt.Look) {
		table = r.bake(opt.Look)
	}
	if table == nil && r.Sharpness == 0 && r.Vignette == 0 {
		parallel(g.in.Dy(), func(from, to int) {
			for y := g.in.Min.Y + from; y < g.in.Min.Y+to; y++ {
				d, step := g.target(dst, y)
				s := src.Pix[y*src.Stride:]
				for x := g.in.Min.X; x < g.in.Max.X; x++ {
					copy(dst.Pix[d:d+4], s[x*4:x*4+4])
					d += step
				}
			}
		})
		return dst
	}

	if r.Sharpness == 0 && r.Vignette == 0 {
		renderColor(dst, src, g, table)
		return dst
	}

	sharpness := float32(r.Sharpness)
	vignette := float32(r.Vignette)
	cx, cy := float32(w-1)/2, float32(h-1)/2
	corner := max(cx*cx+cy*cy, 1)
	parallel(g.in.Dy(), func(from, to int) {
		// Rows of finished colour around the current one, for sharpening.
		load := func(row []rgb, y int) {
			s := src.Pix[y*src.Stride : y*src.Stride+w*4]
			// One extra pixel each side of the crop, for sharpening.
			for x := max(g.in.Min.X-1, 0); x < min(g.in.Max.X+1, w); x++ {
				c := rgb{float32(s[x*4]) / 255, float32(s[x*4+1]) / 255, float32(s[x*4+2]) / 255}
				if table != nil {
					c = clamp01(table.at(c))
				}
				row[x] = c
			}
		}
		first := g.in.Min.Y + from
		above, here, below := make([]rgb, w), make([]rgb, w), make([]rgb, w)
		load(here, first)
		if sharpness > 0 {
			load(above, max(first-1, 0))
		}
		for y := first; y < g.in.Min.Y+to; y++ {
			if sharpness > 0 {
				load(below, min(y+1, h-1))
			}
			d, step := g.target(dst, y)
			dy := float32(y) - cy
			for x := g.in.Min.X; x < g.in.Max.X; x++ {
				c := here[x]
				if sharpness > 0 {
					// Brightness only, so edges don't pick up colour.
					edge := sharpness * (4*luma(c) - luma(above[x]) - luma(below[x]) -
						luma(here[max(x-1, 0)]) - luma(here[min(x+1, w-1)]))
					c = clamp01(rgb{c[0] + edge, c[1] + edge, c[2] + edge})
				}
				if vignette > 0 {
					dx := float32(x) - cx
					// From 40 % of the way to the corner, smoothly.
					t := float32(math.Sqrt(float64((dx*dx + dy*dy) / corner)))
					t = min(max((t-0.4)/0.6, 0), 1)
					k := 1 - 0.8*vignette*t*t*(3-2*t)
					c[0], c[1], c[2] = c[0]*k, c[1]*k, c[2]*k
				}
				q := dst.Pix[d : d+4 : d+4]
				q[0], q[1], q[2] = uint8(c[0]*255+0.5), uint8(c[1]*255+0.5), uint8(c[2]*255+0.5)
				q[3] = src.Pix[y*src.Stride+x*4+3]
				d += step
			}
			if sharpness > 0 {
				above, here, below = here, below, above
			} else if y+1 < g.in.Min.Y+to {
				load(here, y+1)
			}
		}
	})
	return dst
}

// renderColor is Render for a recipe with no sharpening or vignette, the usual
// case and the one to keep fast: Cube.at, with the cell and fraction of each
// 8-bit value looked up.
func renderColor(dst, src *image.NRGBA, g geometry, table *Cube) {
	n := table.size
	var cell [256]int32
	var frac [256]float32
	for v := range 256 {
		f := float32(v) / 255 * float32(n-1)
		cell[v] = int32(min(int(f), n-2))
		frac[v] = f - float32(cell[v])
	}
	entries := table.entries
	parallel(g.in.Dy(), func(from, to int) {
		for y := g.in.Min.Y + from; y < g.in.Min.Y+to; y++ {
			d, step := g.target(dst, y)
			s := src.Pix[y*src.Stride+g.in.Min.X*4 : y*src.Stride+g.in.Max.X*4]
			for ; len(s) >= 4; s = s[4:] {
				r, gr, b := s[0], s[1], s[2]
				base := (int(cell[b])*n+int(cell[gr]))*n + int(cell[r])
				d1, d2, d3 := 1, n, n*n
				w1, w2, w3 := frac[r], frac[gr], frac[b]
				if w1 < w2 {
					w1, w2, d1, d2 = w2, w1, d2, d1
				}
				if w2 < w3 {
					w2, w3, d2, d3 = w3, w2, d3, d2
				}
				if w1 < w2 {
					w1, w2, d1, d2 = w2, w1, d2, d1
				}
				e0, e1 := &entries[base], &entries[base+d1]
				e2, e3 := &entries[base+d1+d2], &entries[base+d1+d2+d3]
				k0, k1, k2, k3 := (1-w1)*255, (w1-w2)*255, (w2-w3)*255, w3*255
				q := dst.Pix[d : d+4 : d+4]
				q[0] = toByte(e0[0]*k0 + e1[0]*k1 + e2[0]*k2 + e3[0]*k3)
				q[1] = toByte(e0[1]*k0 + e1[1]*k1 + e2[1]*k2 + e3[1]*k3)
				q[2] = toByte(e0[2]*k0 + e1[2]*k1 + e2[2]*k2 + e3[2]*k3)
				q[3] = s[3]
				d += step
			}
		}
	})
}

// toByte rounds 0…255, limiting what lies outside.
func toByte(v float32) uint8 {
	return uint8(min(max(int32(v+0.5), 0), 255))
}

// geometry is where the photo's pixels go once rotated and cropped.
type geometry struct {
	w, h     int
	rotation int
	in       image.Rectangle // the part of the photo that is kept
	out      image.Rectangle // the same part, in the rotated photo
}

func newGeometry(w, h int, r Recipe, skipCrop bool) geometry {
	g := geometry{w: w, h: h, rotation: r.Rotation}
	rw, rh := w, h
	if r.Rotation%180 != 0 {
		rw, rh = h, w
	}
	g.out = image.Rect(0, 0, rw, rh)
	if c := r.Crop; c != nil && !skipCrop {
		// Whole pixels outwards, forgiving the fractions' rounding. The limits
		// keep a wild value from overflowing an int.
		lo := func(f float64, n int) int { return int(math.Floor(min(max(f, 0), 1)*float64(n) + 1e-6)) }
		hi := func(f float64, n int) int { return int(math.Ceil(min(max(f, 0), 1)*float64(n) - 1e-6)) }
		x, y := c[0][0], c[0][1]
		rect := image.Rectangle{
			Min: image.Pt(lo(x, rw), lo(y, rh)),
			Max: image.Pt(hi(x+c[1][0], rw), hi(y+c[1][1], rh)),
		}
		if !rect.Empty() {
			g.out = rect
		}
	}
	o := g.out
	switch r.Rotation {
	case 90:
		g.in = image.Rect(o.Min.Y, h-o.Max.X, o.Max.Y, h-o.Min.X)
	case 180:
		g.in = image.Rect(w-o.Max.X, h-o.Max.Y, w-o.Min.X, h-o.Min.Y)
	case 270:
		g.in = image.Rect(w-o.Max.Y, o.Min.X, w-o.Min.Y, o.Max.X)
	default:
		g.in = o
	}
	return g
}

// target is where row y of the kept part starts in dst.Pix, and how far apart
// its pixels are there.
func (g geometry) target(dst *image.NRGBA, y int) (start, step int) {
	x := g.in.Min.X
	var u, v int
	switch g.rotation {
	case 90:
		u, v, step = g.h-1-y, x, dst.Stride
	case 180:
		u, v, step = g.w-1-x, g.h-1-y, -4
	case 270:
		u, v, step = y, g.w-1-x, -dst.Stride
	default:
		u, v, step = x, y, 4
	}
	return (v-g.out.Min.Y)*dst.Stride + (u-g.out.Min.X)*4, step
}

// parallel splits 0…n between the CPU cores.
func parallel(n int, f func(from, to int)) {
	workers := min(runtime.GOMAXPROCS(0), n)
	var wg sync.WaitGroup
	for i := range workers {
		wg.Go(func() { f(n*i/workers, n*(i+1)/workers) })
	}
	wg.Wait()
}
