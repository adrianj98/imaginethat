package edit

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"math"
	"strconv"
	"strings"
)

type rgb [3]float32

// Cube is a 3D colour lookup table: size³ colours, red changing fastest, then
// green, then blue.
type Cube struct {
	size    int
	entries []rgb
}

func generateCube(size int, f func(rgb) rgb) *Cube {
	c := &Cube{size: size, entries: make([]rgb, size*size*size)}
	step := 1 / float32(size-1)
	parallel(size, func(from, to int) {
		for b := from; b < to; b++ {
			i := b * size * size
			for g := 0; g < size; g++ {
				for r := 0; r < size; r++ {
					c.entries[i] = f(rgb{float32(r) * step, float32(g) * step, float32(b) * step})
					i++
				}
			}
		}
	})
	return c
}

// at looks up a colour in 0…1, interpolating within the tetrahedron it falls
// in. That keeps greys exactly grey, and the tetrahedra meet where the order
// of the channels changes, which is where vibrance has its creases.
func (c *Cube) at(p rgb) rgb {
	n := c.size
	s := float32(n - 1)
	fr, fg, fb := p[0]*s, p[1]*s, p[2]*s
	ir, ig, ib := min(int(fr), n-2), min(int(fg), n-2), min(int(fb), n-2)
	fr, fg, fb = fr-float32(ir), fg-float32(ig), fb-float32(ib)

	base := (ib*n+ig)*n + ir
	// Walk from the cell's low corner to its high one, largest fraction first.
	d1, d2, d3 := 1, n, n*n
	w1, w2, w3 := fr, fg, fb
	if w1 < w2 {
		w1, w2, d1, d2 = w2, w1, d2, d1
	}
	if w2 < w3 {
		w2, w3, d2, d3 = w3, w2, d3, d2
	}
	if w1 < w2 {
		w1, w2, d1, d2 = w2, w1, d2, d1
	}
	e0 := &c.entries[base]
	e1 := &c.entries[base+d1]
	e2 := &c.entries[base+d1+d2]
	e3 := &c.entries[base+d1+d2+d3]
	k0, k1, k2 := 1-w1, w1-w2, w2-w3
	return rgb{
		e0[0]*k0 + e1[0]*k1 + e2[0]*k2 + e3[0]*w3,
		e0[1]*k0 + e1[1]*k1 + e2[1]*k2 + e3[1]*w3,
		e0[2]*k0 + e1[2]*k1 + e2[2]*k2 + e3[2]*w3,
	}
}

// ParseCube reads an Adobe/Resolve .cube 3D LUT.
func ParseCube(r io.Reader) (*Cube, error) {
	var c Cube
	line := 0
	sc := bufio.NewScanner(r)
	for sc.Scan() {
		line++
		text := strings.TrimSpace(sc.Text())
		if text == "" || text[0] == '#' {
			continue
		}
		f := strings.Fields(text)
		switch f[0] {
		case "TITLE":
		case "LUT_1D_SIZE":
			return nil, errors.New("a 1D LUT isn't supported")
		case "LUT_3D_SIZE":
			if len(f) != 2 {
				return nil, fmt.Errorf("line %d: bad LUT size", line)
			}
			n, err := strconv.Atoi(f[1])
			if err != nil {
				return nil, fmt.Errorf("line %d: bad LUT size", line)
			}
			if n < 2 || n > 64 {
				return nil, fmt.Errorf("a LUT size of %d isn't supported (2 to 64)", n)
			}
			c = Cube{size: n, entries: make([]rgb, 0, n*n*n)}
		case "DOMAIN_MIN", "DOMAIN_MAX", "LUT_3D_INPUT_RANGE":
			want := map[string]string{
				"DOMAIN_MIN": "[0 0 0]", "DOMAIN_MAX": "[1 1 1]", "LUT_3D_INPUT_RANGE": "[0 1]",
			}[f[0]]
			var got []float64
			for _, s := range f[1:] {
				v, err := strconv.ParseFloat(s, 64)
				if err != nil {
					return nil, fmt.Errorf("line %d: not a number", line)
				}
				got = append(got, v)
			}
			if fmt.Sprint(got) != want {
				return nil, errors.New("an input range other than 0 to 1 isn't supported")
			}
		default:
			_, err := strconv.ParseFloat(f[0], 32)
			if c.size == 0 {
				if err != nil {
					continue // an unknown keyword before the size is metadata
				}
				return nil, errors.New("the file has no LUT_3D_SIZE line")
			}
			if len(f) != 3 {
				return nil, fmt.Errorf("line %d isn't three numbers", line)
			}
			if len(c.entries) == cap(c.entries) {
				return nil, fmt.Errorf("more than the expected %d colours", cap(c.entries))
			}
			var e rgb
			for i, s := range f {
				v, err := strconv.ParseFloat(s, 32)
				if err != nil || math.IsNaN(v) || math.IsInf(v, 0) {
					return nil, fmt.Errorf("line %d isn't three numbers", line)
				}
				e[i] = float32(v)
			}
			c.entries = append(c.entries, e)
		}
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	if c.size == 0 {
		return nil, errors.New("the file has no LUT_3D_SIZE line")
	}
	if want := c.size * c.size * c.size; len(c.entries) != want {
		return nil, fmt.Errorf("expected %d colours, found %d", want, len(c.entries))
	}
	return &c, nil
}

// BuiltInLook returns the look with a "builtin:" id, or nil. The formulas are
// the Mac app's (LookLibrary.swift).
func BuiltInLook(id string) *Cube {
	f, ok := map[string]func(rgb) rgb{
		"builtin:mono": func(c rgb) rgb { y := luma(c); return rgb{y, y, y} },
		"builtin:noir": func(c rgb) rgb { y := luma(c); y = y * y * (3 - 2*y); return rgb{y, y, y} },
		"builtin:sepia": func(c rgb) rgb {
			y := luma(c)
			return rgb{y*1.07 + 0.03, y*0.95 + 0.01, y * 0.75}
		},
		"builtin:warm": func(c rgb) rgb { return rgb{c[0]*1.06 + 0.02, c[1] * 1.01, c[2] * 0.88} },
		"builtin:cool": func(c rgb) rgb { return rgb{c[0] * 0.9, c[1], c[2]*1.08 + 0.02} },
		"builtin:fade": func(c rgb) rgb {
			y := luma(c)
			for i := range c {
				c[i] = (c[i]*0.85+y*0.15)*0.82 + 0.1
			}
			return c
		},
	}[id]
	if !ok {
		return nil
	}
	return generateCube(33, func(c rgb) rgb { return clamp01(f(c)) })
}

// NewCube makes a table from size³ RGBA colours, red changing fastest; their
// alpha is ignored.
func NewCube(size int, rgba []float32) (*Cube, error) {
	if size < 2 || size > 64 || len(rgba) != size*size*size*4 {
		return nil, fmt.Errorf("bad colour table: size %d, %d numbers", size, len(rgba))
	}
	c := &Cube{size: size, entries: make([]rgb, size*size*size)}
	for i := range c.entries {
		c.entries[i] = rgb(rgba[i*4 : i*4+3])
	}
	return c, nil
}
