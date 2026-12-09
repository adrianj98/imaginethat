package main

/*
#include "shim.h"
*/
import "C"

import (
	"encoding/json"
	"errors"
	"image"
	"unsafe"

	"github.com/adrianm/imagethat/core/edit"
)

// editSource views the host's pixels without copying them. They are only read
// during the call.
func editSource(src *C.uint8_t, width, height, stride C.int) (*image.NRGBA, error) {
	w, h, s := int(width), int(height), int(stride)
	if src == nil || w <= 0 || h <= 0 || s < w*4 {
		return nil, errors.New("no photo to edit")
	}
	return &image.NRGBA{
		Pix:    unsafe.Slice((*byte)(unsafe.Pointer(src)), s*h),
		Stride: s,
		Rect:   image.Rect(0, 0, w, h),
	}, nil
}

//export GocryptfsEditRender
func GocryptfsEditRender(src *C.uint8_t, width, height, stride C.int, recipeJSON *C.char,
	cube *C.float, cubeSize C.int, skipCrop C.int, outWidth, outHeight *C.int) C.DecryptResult {
	fail := func(err error) C.DecryptResult { return C.DecryptResult{error: C.CString(err.Error())} }
	m, err := editSource(src, width, height, stride)
	if err != nil {
		return fail(err)
	}
	r, err := edit.ParseRecipe([]byte(C.GoString(recipeJSON)))
	if err != nil {
		return fail(err)
	}
	opt := edit.Options{SkipCrop: skipCrop != 0}
	if cube != nil {
		n := int(cubeSize)
		if n < 2 || n > 64 {
			return fail(errors.New("bad colour table"))
		}
		if opt.Look, err = edit.NewCube(n, unsafe.Slice((*float32)(unsafe.Pointer(cube)), n*n*n*4)); err != nil {
			return fail(err)
		}
	}
	out := edit.Render(m, r, opt)
	*outWidth, *outHeight = C.int(out.Rect.Dx()), C.int(out.Rect.Dy())
	return toCResult(out.Pix)
}

//export GocryptfsEditAuto
func GocryptfsEditAuto(src *C.uint8_t, width, height, stride C.int, recipeJSON *C.char) *C.char {
	m, err := editSource(src, width, height, stride)
	if err != nil {
		return nil
	}
	r, err := edit.ParseRecipe([]byte(C.GoString(recipeJSON)))
	if err != nil {
		return nil
	}
	r, ok := edit.Auto(m, r)
	if !ok {
		return nil
	}
	b, err := json.Marshal(r)
	if err != nil {
		return nil
	}
	return C.CString(string(b))
}

//export GocryptfsEditPresets
func GocryptfsEditPresets(recipeJSON *C.char) *C.char {
	r, err := edit.ParseRecipe([]byte(C.GoString(recipeJSON)))
	if err != nil {
		return nil
	}
	b, err := json.Marshal(edit.Presets(r))
	if err != nil {
		return nil
	}
	return C.CString(string(b))
}
