package insta360

import "encoding/binary"

// Field walks a protobuf message by field numbers: Field(b, 1, 2) is field 2
// of the message in field 1. It returns the bytes of a length-delimited field
// or the value of a varint field, and whether the field was found. It reads
// only what the camera sends; there is no schema.
func Field(b []byte, path ...int) (value []byte, varint uint64, ok bool) {
	for i, want := range path {
		value, varint, ok = field(b, want)
		if !ok {
			return nil, 0, false
		}
		if i < len(path)-1 {
			if value == nil {
				return nil, 0, false
			}
			b = value
		}
	}
	return value, varint, ok
}

func field(b []byte, want int) ([]byte, uint64, bool) {
	for len(b) > 0 {
		key, n := binary.Uvarint(b)
		if n <= 0 {
			return nil, 0, false
		}
		b = b[n:]
		num, wire := int(key>>3), key&7
		switch wire {
		case 0:
			v, n := binary.Uvarint(b)
			if n <= 0 {
				return nil, 0, false
			}
			b = b[n:]
			if num == want {
				return nil, v, true
			}
		case 2:
			l, n := binary.Uvarint(b)
			if n <= 0 || uint64(len(b)-n) < l {
				return nil, 0, false
			}
			v := b[n : n+int(l)]
			b = b[n+int(l):]
			if num == want {
				return v, 0, true
			}
		case 1:
			if len(b) < 8 {
				return nil, 0, false
			}
			b = b[8:]
		case 5:
			if len(b) < 4 {
				return nil, 0, false
			}
			b = b[4:]
		default:
			return nil, 0, false
		}
	}
	return nil, 0, false
}
