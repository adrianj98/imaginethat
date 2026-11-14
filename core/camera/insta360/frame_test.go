package insta360

import (
	"bufio"
	"bytes"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func mustHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(strings.ReplaceAll(s, " ", ""))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestEncodeStartCapture(t *testing.T) {
	got, err := EncodeMessage(StartCapture, 1, nil)
	if err != nil {
		t.Fatal(err)
	}
	want := mustHex(t, "10000000 040000 0400 02 010000 80 0000")
	if !bytes.Equal(got, want) {
		t.Errorf("got %x, want %x", got, want)
	}
}

func TestEncodeSync(t *testing.T) {
	want := append(mustHex(t, "11000000 060000"), "syNceNdinS"...)
	if got := EncodeSync(); !bytes.Equal(got, want) {
		t.Errorf("got %x, want %x", got, want)
	}
	if got, want := EncodeKeepAlive(), mustHex(t, "07000000050000"); !bytes.Equal(got, want) {
		t.Errorf("keep-alive %x, want %x", got, want)
	}
}

// 0x0C is DELETE_FILES on this camera; nothing outside the allowlist may be encoded.
func TestDeleteIsNotAllowed(t *testing.T) {
	for _, code := range []Code{0x0C, 0x08, 0x22} {
		got, err := EncodeMessage(code, 1, nil)
		if !errors.Is(err, ErrNotAllowed) || got != nil {
			t.Errorf("EncodeMessage(%#x) = %x, %v; want nil, ErrNotAllowed", code, got, err)
		}
	}
}

func TestChunks(t *testing.T) {
	frame := make([]byte, 66)
	for i := range frame {
		frame[i] = byte(i)
	}
	cs := Chunks(frame)
	var sizes []int
	var joined []byte
	for _, c := range cs {
		sizes = append(sizes, len(c))
		joined = append(joined, c...)
	}
	if len(sizes) != 4 || sizes[0] != 20 || sizes[1] != 20 || sizes[2] != 20 || sizes[3] != 6 {
		t.Errorf("chunk sizes %v, want [20 20 20 6]", sizes)
	}
	if !bytes.Equal(joined, frame) {
		t.Error("chunks do not join back to the frame")
	}
}

// stopReply is the STOP_CAPTURE reply recorded from the user's X5
// (testdata/ble/record.hex). The protocol doc shows the path with a leading
// "./"; the camera sends none.
const stopReply = "42000000040000c800020400008000000a300a2e2f4443494d2f43616d65726130312f5649445f32303138313030355f3139323430335f30305f3031302e696e7376"

func TestReassembleStopReply(t *testing.T) {
	frame := mustHex(t, stopReply)
	var r Reassembler
	var got []Frame
	for _, c := range Chunks(frame) {
		fs, err := r.Push(c)
		if err != nil {
			t.Fatal(err)
		}
		got = append(got, fs...)
	}
	if len(got) != 1 {
		t.Fatalf("%d frames, want 1", len(got))
	}
	f := got[0]
	if f.Type != 4 || f.Code != 0xC8 || f.Seq != 4 || f.Flags != 0x80 {
		t.Errorf("frame %+v", f)
	}
	path, _, ok := Field(f.Body, 1, 1)
	if !ok || string(path) != "/DCIM/Camera01/VID_20181005_192403_00_010.insv" {
		t.Errorf("path %q, %v", path, ok)
	}
}

func TestReassembleJoinedAndSplit(t *testing.T) {
	keepAlive := mustHex(t, "07000000050000")
	status := mustHex(t, "18000000040000c800020100008000000a06080010005000")
	var r Reassembler
	first, err := r.Push(append(append([]byte{}, keepAlive...), status...))
	if err != nil {
		t.Fatal(err)
	}
	// A frame split two bytes into its length prefix.
	a, err := r.Push(status[:2])
	if err != nil {
		t.Fatal(err)
	}
	b, err := r.Push(status[2:])
	if err != nil {
		t.Fatal(err)
	}
	all := append(append(first, a...), b...)
	if len(all) != 3 || all[0].Type != 5 || all[1].Code != 0xC8 || all[2].Code != 0xC8 || len(a) != 0 {
		t.Fatalf("frames %+v (from the split: %d before completion)", all, len(a))
	}
}

func TestReassembleRejectsBadLength(t *testing.T) {
	var r Reassembler
	if _, err := r.Push(mustHex(t, "04000000")); err == nil {
		t.Error("length 4 accepted")
	}
	if _, err := r.Push(mustHex(t, "01000100 04")); err == nil {
		t.Error("length 65537 accepted")
	}
	// The reassembler drops the leftovers and decodes the next good frame.
	fs, _ := r.Push(mustHex(t, "07000000050000"))
	if len(fs) != 1 || fs[0].Type != 5 {
		t.Errorf("after bad lengths: %v", fs)
	}
}

// Every frame recorded from the user's X5 decodes.
func TestRecordedFramesDecode(t *testing.T) {
	files, _ := filepath.Glob("testdata/ble/*.hex")
	if len(files) == 0 {
		t.Fatal("no recordings")
	}
	n := 0
	for _, name := range files {
		f, err := os.Open(name)
		if err != nil {
			t.Fatal(err)
		}
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			line := sc.Text()
			if !strings.HasPrefix(line, "< ") {
				continue
			}
			var r Reassembler
			fs, err := r.Push(mustHex(t, line[2:]))
			if err != nil || len(fs) != 1 {
				t.Errorf("%s: %s: %v, %d frames", name, line, err, len(fs))
			}
			n++
		}
		f.Close()
	}
	if n == 0 {
		t.Error("no received frames in the recordings")
	}
}

// After an error the next chunk may start partway through a frame, and its
// first bytes may look like a believable length. The reassembler must not
// hold everything after it waiting for that length; it finds the next frame.
func TestReassembleResyncsAfterAMisalignedChunk(t *testing.T) {
	status := mustHex(t, "18000000040000c800020100008000000a06080010005000")
	var r Reassembler
	// The tail of some frame: "10 00 00 00" reads as length 16, but the byte
	// after it (0x80) is not a packet type.
	junk := mustHex(t, "1000000080000000")
	fs, _ := r.Push(append(append([]byte{}, junk...), status...))
	var got []Frame
	got = append(got, fs...)
	more, _ := r.Push(mustHex(t, "07000000050000"))
	got = append(got, more...)
	if len(got) != 2 || got[0].Code != 0xC8 || got[1].Type != 5 {
		t.Fatalf("frames after misaligned junk: %+v", got)
	}
}

func TestReassembleRejectsShortMessage(t *testing.T) {
	// A type-4 frame shorter than its 12-byte header cannot be a message.
	var r Reassembler
	fs, _ := r.Push(append(mustHex(t, "08000000040000c8"), mustHex(t, "07000000050000")...))
	if len(fs) != 1 || fs[0].Type != 5 {
		t.Fatalf("frames %+v", fs)
	}
}
