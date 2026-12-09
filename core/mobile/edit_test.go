package mobile

import (
	"bytes"
	"image/jpeg"
	"image/png"
	"testing"
)

func TestEditor(t *testing.T) {
	e, err := NewEditor(4, 3)
	if err != nil {
		t.Fatal(err)
	}
	row := bytes.Repeat([]byte{200, 100, 50, 255}, 4)
	for y := range 3 {
		if err := e.SetRows(y, row); err != nil {
			t.Fatal(err)
		}
	}
	if e.SetRows(3, row) == nil || e.SetRows(2, append(row, row...)) == nil || e.SetRows(0, row[:5]) == nil {
		t.Error("took rows outside the photo")
	}
	p, err := e.Render(`{"rotation":90,"look":"builtin:mono"}`, false)
	if err != nil || p.Width() != 3 || p.Height() != 4 {
		t.Fatalf("%v %v", p, err)
	}
	if b := p.Rows(3, 99); len(b) != 12 || b[0] != b[1] || len(p.Rows(4, 1)) != 0 {
		t.Errorf("rows %v", b)
	}
	// A look that isn't here is skipped.
	if p, err := e.Render(`{"look":"file:none.cube"}`, false); err != nil || !bytes.Equal(p.Rows(0, 1), row) {
		t.Errorf("missing look: %v", err)
	}
	j, err := e.Export(`{"crop":[[0,0],[0.5,1]]}`, "jpeg", nil)
	if err != nil {
		t.Fatal(err)
	}
	if m, err := jpeg.Decode(bytes.NewReader(j)); err != nil || m.Bounds().Dx() != 2 {
		t.Errorf("jpeg: %v", err)
	}
	g, err := e.Export(`{}`, "png", nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := png.Decode(bytes.NewReader(g)); err != nil {
		t.Error(err)
	}
	if s, err := e.Auto(`{}`); err != nil || s != "" {
		t.Errorf("auto on a blank photo: %q %v", s, err)
	}
	e.Close()
	if _, err := e.Render(`{}`, false); err == nil {
		t.Error("rendered after Close")
	}
	if _, err := NewEditor(1<<40, 1<<40); err == nil {
		t.Error("made an absurd editor")
	}
}
