package edit

import (
	"bytes"
	"encoding/binary"
	"image"
	"image/color"
	"testing"
)

// ramp is a muted picture with brightness spread evenly from lo to hi.
func ramp(lo, hi int) *image.NRGBA {
	m := image.NewNRGBA(image.Rect(0, 0, 200, 100))
	for y := range 100 {
		for x := range 200 {
			v := lo + (hi-lo)*x/199
			m.SetNRGBA(x, y, color.NRGBA{uint8(min(v+10, 255)), uint8(v), uint8(max(v-10, 0)), 255})
		}
	}
	return m
}

func TestAuto(t *testing.T) {
	cur := NewRecipe()
	cur.Rotation, cur.Vignette, cur.Warmth, cur.Brightness = 90, 0.4, 0.7, 0.5
	dark, ok := Auto(ramp(5, 90), cur)
	if !ok || dark.Exposure < 0.4 {
		t.Errorf("dark: %+v", dark)
	}
	if dark.Rotation != 90 || dark.Vignette != 0.4 || dark.Warmth != 0 || dark.Brightness != 0 {
		t.Errorf("kept the wrong sliders: %+v", dark)
	}
	if b, _ := Auto(ramp(60, 250), NewRecipe()); b.Exposure != 0 || b.Contrast != 1 {
		t.Errorf("a bright photo changed: %+v", b)
	}
	if f, _ := Auto(ramp(90, 160), NewRecipe()); f.Contrast <= 1 {
		t.Errorf("a flat photo kept its contrast: %+v", f)
	}
	for _, v := range []uint8{0, 128, 255} {
		if _, ok := Auto(flat(30, 30, color.NRGBA{v, v, v, 255}), NewRecipe()); ok {
			t.Errorf("a blank picture (%d) changed", v)
		}
	}
	if _, ok := Auto(flat(9, 9, color.NRGBA{}), NewRecipe()); ok {
		t.Error("a transparent picture changed")
	}
}

func exifJPEG(o binary.AppendByteOrder, magic string) []byte {
	// IFD0 at 8: orientation 6; IFD1 at 26: a 4-byte thumbnail at 56.
	t := []byte(magic)
	t = o.AppendUint32(t, 8)
	entry := func(tag, typ uint16, v uint32) {
		t = o.AppendUint16(o.AppendUint16(t, tag), typ)
		t = o.AppendUint32(t, 1)
		if typ == 3 {
			t = o.AppendUint16(o.AppendUint16(t, uint16(v)), 0)
		} else {
			t = o.AppendUint32(t, v)
		}
	}
	t = o.AppendUint16(t, 1)
	entry(0x0112, 3, 6)
	t = o.AppendUint32(t, 26)
	t = o.AppendUint16(t, 2)
	entry(0x0201, 4, 56)
	entry(0x0202, 4, 4)
	t = o.AppendUint32(t, 0)
	t = append(t, "THMB"...)
	body := append([]byte("Exif\x00\x00"), t...)
	out := []byte{0xFF, 0xD8, 0xFF, 0xE1}
	out = binary.BigEndian.AppendUint16(out, uint16(len(body)+2))
	return append(append(out, body...), 0xFF, 0xD9)
}

func TestCarryExif(t *testing.T) {
	plain := []byte{0xFF, 0xD8, 0xFF, 0xD9}
	for magic, o := range map[string]binary.AppendByteOrder{"II*\x00": binary.LittleEndian, "MM\x00*": binary.BigEndian} {
		src := exifJPEG(o, magic)
		before := bytes.Clone(src)
		got := CarryExif(plain, src)
		if !bytes.Equal(src, before) {
			t.Error("changed the original")
		}
		if bytes.Contains(got, []byte("THMB")) || !bytes.Contains(got, []byte("Exif")) {
			t.Errorf("%q: %x", magic, got)
		}
		order := o.(binary.ByteOrder)
		if v := order.Uint16(got[12+8+2+8:]); v != 1 {
			t.Errorf("%q: orientation %d", magic, v)
		}
		// Cut anywhere, it must not crash.
		for i := range src {
			CarryExif(plain, src[:i])
		}
	}
	if got := CarryExif(plain, []byte("PNG")); !bytes.Equal(got, plain) {
		t.Error("made up Exif")
	}
}

func FuzzCarryExif(f *testing.F) {
	f.Add(exifJPEG(binary.LittleEndian, "II*\x00"))
	f.Fuzz(func(t *testing.T, b []byte) { CarryExif([]byte{0xFF, 0xD8}, b) })
}
