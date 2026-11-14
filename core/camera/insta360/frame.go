// Package insta360 controls an Insta360 X5 over Bluetooth LE and over the
// camera's OSC Wi-Fi API. The Bluetooth protocol is not published: it follows
// the description in github.com/soul667/insta360-x5-toolkit
// (docs/x5-ble-protocol.md, MIT) and frames recorded from a real X5 in
// testdata/ble.
package insta360

import (
	"encoding/binary"
	"errors"
	"fmt"
)

// Code is a message code: a command, a reply status or a notification.
type Code uint16

// The only commands this package will ever send. Codes are shared with the
// camera's TCP protocol, where 0x0C deletes files, so an unknown code is
// never sent on a guess.
const (
	TakePicture   Code = 0x03
	StartCapture  Code = 0x04
	StopCapture   Code = 0x05
	CaptureStatus Code = 0x0F
	OpenWiFi      Code = 0x21
)

// Notification codes the camera pushes.
const (
	NoteCaptureStatus Code = 0x2010
	NoteStorageUpdate Code = 0x2006
)

// Reply statuses.
const (
	StatusOK Code = 0xC8 // 200
)

var allowed = map[Code]bool{TakePicture: true, StartCapture: true, StopCapture: true, CaptureStatus: true, OpenWiFi: true}

// ErrNotAllowed is returned for a command outside the allowlist.
var ErrNotAllowed = errors.New("insta360: command not allowed")

// Packet types (the first payload byte).
const (
	typeMessage   = 0x04
	typeKeepAlive = 0x05
	typeSync      = 0x06
)

const (
	headerLen   = 12 // message header after the length prefix
	maxFrameLen = 64 << 10
	chunkSize   = 20
	flagCommand = 0x80
)

var syncMagic = []byte("syNceNdinS")

// Frame is one decoded network frame. For a message, Code, Seq, Flags and Body
// are set; for other types only Type and Body (what follows the type byte).
type Frame struct {
	Type  byte
	Code  Code
	Seq   uint32
	Flags byte
	Body  []byte
}

func withLength(payload []byte) []byte {
	out := make([]byte, 4, 4+len(payload))
	binary.LittleEndian.PutUint32(out, uint32(4+len(payload)))
	return append(out, payload...)
}

// EncodeMessage builds a command frame. seq is the low 24 bits used.
func EncodeMessage(code Code, seq uint32, body []byte) ([]byte, error) {
	if !allowed[code] {
		return nil, fmt.Errorf("%w: %#x", ErrNotAllowed, uint16(code))
	}
	p := make([]byte, headerLen, headerLen+len(body))
	p[0] = typeMessage
	binary.LittleEndian.PutUint16(p[3:5], uint16(code))
	p[5] = 0x02 // protobuf content
	p[6], p[7], p[8] = byte(seq), byte(seq>>8), byte(seq>>16)
	p[9] = flagCommand
	return withLength(append(p, body...)), nil
}

// EncodeSync builds the handshake frame the camera echoes.
func EncodeSync() []byte { return withLength(append([]byte{typeSync, 0, 0}, syncMagic...)) }

// EncodeKeepAlive builds a keep-alive frame.
func EncodeKeepAlive() []byte { return withLength([]byte{typeKeepAlive, 0, 0}) }

// Chunks splits a frame into Bluetooth writes of at most 20 bytes.
func Chunks(frame []byte) [][]byte {
	var out [][]byte
	for len(frame) > chunkSize {
		out = append(out, frame[:chunkSize])
		frame = frame[chunkSize:]
	}
	if len(frame) > 0 {
		out = append(out, frame)
	}
	return out
}

// Reassembler joins notification chunks into frames using the length prefix.
type Reassembler struct{ buf []byte }

// Push adds a chunk and returns every frame it completes. On a bad length it
// drops what it holds and returns an error.
func (r *Reassembler) Push(chunk []byte) ([]Frame, error) {
	r.buf = append(r.buf, chunk...)
	var out []Frame
	for len(r.buf) >= 4 {
		n := int(binary.LittleEndian.Uint32(r.buf))
		if n < 5 || n > maxFrameLen {
			r.buf = nil
			return out, fmt.Errorf("insta360: bad frame length %d", n)
		}
		if len(r.buf) < n {
			break
		}
		f, err := decode(r.buf[4:n])
		r.buf = r.buf[n:]
		if err != nil {
			r.buf = nil
			return out, err
		}
		out = append(out, f)
	}
	if len(r.buf) == 0 {
		r.buf = nil
	}
	return out, nil
}

func decode(p []byte) (Frame, error) {
	f := Frame{Type: p[0]}
	if f.Type != typeMessage {
		f.Body = append([]byte(nil), p[1:]...)
		return f, nil
	}
	if len(p) < headerLen {
		return Frame{}, fmt.Errorf("insta360: message of %d bytes", len(p))
	}
	f.Code = Code(binary.LittleEndian.Uint16(p[3:5]))
	f.Seq = uint32(p[6]) | uint32(p[7])<<8 | uint32(p[8])<<16
	f.Flags = p[9]
	f.Body = append([]byte(nil), p[headerLen:]...)
	return f, nil
}
