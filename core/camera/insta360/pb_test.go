package insta360

import "testing"

func TestFieldVarint(t *testing.T) {
	// Status reply body: field 1 { field 1 = 0, field 2 = 0, field 10 = 0 }.
	body := mustHex(t, "0a06080010005000")
	inner, _, ok := Field(body, 1)
	if !ok || len(inner) != 6 {
		t.Fatalf("field 1 = %x, %v", inner, ok)
	}
	if _, v, ok := Field(body, 1, 10); !ok || v != 0 {
		t.Errorf("field 1.10 = %d, %v", v, ok)
	}
	// Recording notification: field 1 = 0x18.
	if _, v, ok := Field(mustHex(t, "081810003800"), 1); !ok || v != 0x18 {
		t.Errorf("field 1 = %d, %v", v, ok)
	}
	if _, _, ok := Field(body, 7); ok {
		t.Error("missing field reported present")
	}
	// A truncated body is not a panic.
	if _, _, ok := Field(mustHex(t, "0a30"), 1, 1); ok {
		t.Error("truncated field reported present")
	}
}
