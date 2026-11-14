package insta360

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"
)

// oscServer answers OSC commands from a table and records request bodies.
type oscServer struct {
	mu      sync.Mutex
	bodies  []string
	replies map[string]string // command name -> JSON reply
}

func (s *oscServer) handler(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/osc/info":
		fmt.Fprint(w, `{"manufacturer":"Arashi Vision","model":"Insta360 X5","serialNumber":"IAHYA2503SE4WG"}`)
		return
	case "/osc/commands/execute":
	default:
		http.NotFound(w, r)
		return
	}
	raw, _ := io.ReadAll(r.Body)
	s.mu.Lock()
	s.bodies = append(s.bodies, string(raw))
	s.mu.Unlock()
	var req struct{ Name string }
	json.Unmarshal(raw, &req)
	if req.Name == "camera.getLivePreview" {
		w.Header().Set("Content-Type", "multipart/x-mixed-replace; boundary=frame")
		fl := w.(http.Flusher)
		for i := 0; ; i++ {
			jpeg := []byte{0xFF, 0xD8, byte(i), 0xFF, 0xD9}
			_, err := fmt.Fprintf(w, "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: %d\r\n\r\n%s\r\n", len(jpeg), jpeg)
			if err != nil {
				return
			}
			fl.Flush()
			select {
			case <-r.Context().Done():
				return
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
	w.Header().Set("Content-Type", "application/json")
	fmt.Fprint(w, s.replies[req.Name])
}

func newOSCServer(t *testing.T, replies map[string]string) (*oscServer, *OSC) {
	s := &oscServer{replies: replies}
	srv := httptest.NewServer(http.HandlerFunc(s.handler))
	t.Cleanup(srv.Close)
	return s, NewOSC(srv.URL)
}

func TestOptionsParsesReply(t *testing.T) {
	_, o := newOSCServer(t, map[string]string{"camera.getOptions": `{"name":"camera.getOptions","state":"done",
		"results":{"options":{"captureMode":"video","captureModeSupport":["image","video"],"batteryLevel":0.57,"remainingSpace":123456789}}}`})
	opts, err := o.Options(context.Background(), []string{"captureMode", "captureModeSupport", "batteryLevel", "remainingSpace"})
	if err != nil {
		t.Fatal(err)
	}
	if string(opts["captureMode"]) != `"video"` || string(opts["remainingSpace"]) != "123456789" {
		t.Errorf("options %s", opts)
	}
}

func TestSetOptionSendsBody(t *testing.T) {
	s, o := newOSCServer(t, map[string]string{"camera.setOptions": `{"name":"camera.setOptions","state":"done"}`})
	if err := o.SetOption(context.Background(), "captureMode", "video"); err != nil {
		t.Fatal(err)
	}
	want := `{"name":"camera.setOptions","parameters":{"options":{"captureMode":"video"}}}`
	if len(s.bodies) != 1 || s.bodies[0] != want {
		t.Errorf("bodies %q, want %q", s.bodies, want)
	}
}

func TestExecuteRejectsOthers(t *testing.T) {
	s, o := newOSCServer(t, nil)
	for _, name := range []string{"camera.delete", "camera.reset", "camera.setOptions"} {
		if err := o.Execute(context.Background(), name); !errors.Is(err, ErrNotAllowed) {
			t.Errorf("Execute(%s) = %v, want ErrNotAllowed", name, err)
		}
	}
	if len(s.bodies) != 0 {
		t.Errorf("server saw %d requests", len(s.bodies))
	}
}

func TestExecuteAccepted(t *testing.T) {
	_, o := newOSCServer(t, map[string]string{
		"camera.takePicture":  `{"name":"camera.takePicture","state":"inProgress","id":"7"}`,
		"camera.startCapture": `{"name":"camera.startCapture","state":"done"}`,
	})
	for _, name := range []string{"camera.takePicture", "camera.startCapture"} {
		if err := o.Execute(context.Background(), name); err != nil {
			t.Errorf("Execute(%s): %v", name, err)
		}
	}
}

func TestOSCErrorReply(t *testing.T) {
	_, o := newOSCServer(t, map[string]string{"camera.stopCapture": `{"name":"camera.stopCapture","state":"error",
		"error":{"code":"disabledCommand","message":"not recording"}}`})
	err := o.Execute(context.Background(), "camera.stopCapture")
	if err == nil || !bytes.Contains([]byte(err.Error()), []byte("disabledCommand")) {
		t.Errorf("err %v", err)
	}
}

func TestPreviewFrames(t *testing.T) {
	_, o := newOSCServer(t, nil)
	ctx, cancel := context.WithCancel(context.Background())
	var mu sync.Mutex
	var frames [][]byte
	done := make(chan error, 1)
	go func() {
		done <- o.Preview(ctx, func(j []byte) { mu.Lock(); frames = append(frames, j); mu.Unlock() })
	}()
	time.Sleep(80 * time.Millisecond)
	cancel()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("Preview did not return after cancel")
	}
	mu.Lock()
	defer mu.Unlock()
	if len(frames) < 2 {
		t.Fatalf("%d frames", len(frames))
	}
	for _, f := range frames {
		if len(f) != 5 || f[0] != 0xFF || f[1] != 0xD8 || f[4] != 0xD9 {
			t.Errorf("frame %x", f)
		}
	}
}

func TestReachable(t *testing.T) {
	_, o := newOSCServer(t, nil)
	if !o.Reachable(context.Background()) {
		t.Error("server not reachable")
	}
	hang := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { <-r.Context().Done() }))
	defer hang.Close()
	start := time.Now()
	if NewOSC(hang.URL).Reachable(context.Background()) {
		t.Error("hanging server reported reachable")
	}
	if d := time.Since(start); d > 1500*time.Millisecond {
		t.Errorf("took %v", d)
	}
}
