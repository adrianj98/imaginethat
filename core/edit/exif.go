package edit

import (
	"bytes"
	"encoding/binary"
)

// CarryExif returns jpeg with original's Exif block (date, place, camera)
// added. The rotation is already in the pixels, so it is marked upright, and
// the unedited thumbnail is left out. Without a usable block, jpeg is returned
// as it is.
func CarryExif(jpeg, original []byte) []byte {
	seg := exifSegment(original)
	if seg == nil || !bytes.HasPrefix(jpeg, []byte{0xFF, 0xD8}) {
		return jpeg
	}
	out := make([]byte, 0, len(jpeg)+len(seg))
	out = append(out, jpeg[:2]...)
	out = append(out, seg...)
	return append(out, jpeg[2:]...)
}

// exifSegment is a cleaned copy of the file's Exif APP1 segment, or nil.
func exifSegment(b []byte) []byte {
	if !bytes.HasPrefix(b, []byte{0xFF, 0xD8}) {
		return nil
	}
	for i := 2; i+4 <= len(b) && b[i] == 0xFF; {
		marker := b[i+1]
		if marker == 0xFF { // padding
			i++
			continue
		}
		if marker == 0xDA || marker == 0xD9 { // the picture itself, or the end
			return nil
		}
		end := i + 2 + int(binary.BigEndian.Uint16(b[i+2:]))
		if end < i+4 || end > len(b) {
			return nil
		}
		if marker == 0xE1 && bytes.HasPrefix(b[i+4:end], []byte("Exif\x00\x00")) {
			seg := bytes.Clone(b[i:end])
			if !cleanTIFF(seg[10:]) {
				return nil
			}
			return seg
		}
		i = end
	}
	return nil
}

// cleanTIFF sets the orientation to upright and unlinks the thumbnail, wiping
// its bytes. False when the block can't be read.
func cleanTIFF(t []byte) bool {
	if len(t) < 8 {
		return false
	}
	var o binary.ByteOrder
	switch string(t[:4]) {
	case "II*\x00":
		o = binary.LittleEndian
	case "MM\x00*":
		o = binary.BigEndian
	default:
		return false
	}
	// each calls f for every 12-byte entry of the directory at off, and
	// returns where its link to the next directory is.
	each := func(off uint32, f func(tag uint16, e []byte)) (int, bool) {
		if uint64(off)+2 > uint64(len(t)) {
			return 0, false
		}
		n := int(o.Uint16(t[off:]))
		link := int(off) + 2 + n*12
		if link+4 > len(t) {
			return 0, false
		}
		for k := range n {
			e := t[int(off)+2+k*12:]
			f(o.Uint16(e), e[:12])
		}
		return link, true
	}
	link, ok := each(o.Uint32(t[4:]), func(tag uint16, e []byte) {
		if tag == 0x0112 {
			copy(e[8:12], []byte{0, 0, 0, 0})
			o.PutUint16(e[8:], 1)
		}
	})
	if !ok {
		return false
	}
	if next := o.Uint32(t[link:]); next != 0 {
		var start, size uint32
		each(next, func(tag uint16, e []byte) {
			switch tag {
			case 0x0201:
				start = o.Uint32(e[8:])
			case 0x0202:
				size = o.Uint32(e[8:])
			}
		})
		if end := uint64(start) + uint64(size); start > 8 && end <= uint64(len(t)) {
			clear(t[start:end])
		}
		o.PutUint32(t[link:], 0)
	}
	return true
}
