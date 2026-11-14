//go:build shimtest

package main

import (
	"bytes"
	"encoding/json"
	"testing"
)

func startCameras(t *testing.T, bluetooth bool) {
	t.Helper()
	tResetCamera()
	t.Cleanup(tResetCamera)
	cameraOSCBase = "http://127.0.0.1:1" // nothing listens: no Wi-Fi
	if rc := tCameraInit(bluetooth); rc != 0 {
		t.Fatalf("CameraInit = %d", rc)
	}
}

func TestCameraInitOnce(t *testing.T) {
	startCameras(t, true)
	if rc := tCameraInit(true); rc != rcExists {
		t.Errorf("second CameraInit = %d, want %d", rc, rcExists)
	}
}

func TestCameraLinkSpec(t *testing.T) {
	startCameras(t, true)
	var spec struct{ NamePrefix, Service, Write, Notify string }
	jok(t, tCameraLinkSpec(), &spec)
	if spec.NamePrefix != "X5 " || spec.Service != "be80" || spec.Write != "be81" || spec.Notify != "be82" {
		t.Errorf("spec %+v", spec)
	}
}

func TestCameraAttachAndShutter(t *testing.T) {
	startCameras(t, true)
	var id string
	jok(t, tCameraAttach("X5 TEST", 7), &id)
	if id != "X5 TEST" {
		t.Fatalf("id %q", id)
	}
	var list []struct {
		ID        string
		Bluetooth bool
		Battery   int
	}
	jok(t, tCameraList(), &list)
	if len(list) != 1 || !list[0].Bluetooth || list[0].Battery != -1 {
		t.Errorf("list %+v", list)
	}
	jok(t, tCameraShutter(id, "start"), nil)
	start := []byte{0x04, 0x00, 0x00, 0x04, 0x00, 0x02}
	if !bytes.Contains(tCamWritten(7), start) {
		t.Errorf("START_CAPTURE not written: %x", tCamWritten(7))
	}
	var st struct{ Recording bool }
	jok(t, tCameraStatus(id), &st)
	if !st.Recording {
		t.Error("not recording after start")
	}
	waitUntil(t, "a status event", func() bool {
		tCam.Lock()
		defer tCam.Unlock()
		for _, e := range tCam.events {
			var ev struct{ Kind, ID string }
			if json.Unmarshal([]byte(e), &ev) == nil && ev.Kind == "status" && ev.ID == id {
				return true
			}
		}
		return false
	})
}

func TestCameraErrors(t *testing.T) {
	startCameras(t, true)
	var id string
	jok(t, tCameraAttach("X5 TEST", 1), &id)
	wantErr(t, tCameraShutter(id, "rewind"), "not_allowed:")
	wantErr(t, tCameraStatus("X5 NOPE"), "not_found:")
	wantErr(t, tCameraPreviewStart(id), "wifi_not_joined:")
	wantErr(t, tCameraShutter(id, "photo"), "no_route:")
	tCamSet(0x190, false)
	wantErr(t, tCameraShutter(id, "stop"), "rejected:")
	tCamSet(0, false)
	wantErr(t, tCameraShutter(id, "stop"), "timeout:")
	tCamSet(0xC8, true)
	wantErr(t, tCameraShutter(id, "stop"), "unreachable:")
}

func TestCameraBluetoothOff(t *testing.T) {
	startCameras(t, false)
	wantErr(t, tCameraAttach("X5 TEST", 3), "bluetooth_off:")
	if len(tCamWritten(3)) != 0 {
		t.Error("wrote to a link with Bluetooth off")
	}
	var set []struct{ Key string }
	jok(t, tCameraSettings(""), &set)
	if len(set) != 1 || set[0].Key != "captureMode" {
		t.Errorf("settings %+v", set)
	}
}

func TestCameraSetBluetoothOffClosesLinks(t *testing.T) {
	startCameras(t, true)
	var id string
	jok(t, tCameraAttach("X5 TEST", 5), &id)
	tCameraSetBluetooth(false)
	if !tCamClosed(5) {
		t.Error("link not closed")
	}
	var st struct{ Bluetooth bool }
	jok(t, tCameraStatus(id), &st)
	if st.Bluetooth {
		t.Error("still on Bluetooth")
	}
}

func TestCameraDetached(t *testing.T) {
	startCameras(t, true)
	var id string
	jok(t, tCameraAttach("X5 TEST", 9), &id)
	tCameraDetached(id)
	wantErr(t, tCameraShutter(id, "start"), "no_route:")
	// Silence from OPEN_CAMERA_WIFI counts as sent, but not with no link.
	wantErr(t, tCameraWiFiOn(id), "no_route:")
}

func TestCameraWatchWiFiAndBusy(t *testing.T) {
	startCameras(t, true)
	tCameraWatchWiFi(true)
	tCameraWatchWiFi(false) // nothing listens at the test address; it must start and stop cleanly
	var id string
	jok(t, tCameraAttach("X5 TEST", 11), &id)
	tCamSet(0, false) // the camera never answers, so the first press stays in flight
	done := make(chan string, 1)
	go func() { done <- tCameraShutter(id, "start") }()
	waitUntil(t, "the first press to go out", func() bool { return bytes.Contains(tCamWritten(11), []byte{0x04, 0x00, 0x00, 0x04, 0x00}) })
	wantErr(t, tCameraShutter(id, "start"), "busy:")
	wantErr(t, <-done, "timeout:")
}
