package insta360

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"mime"
	"mime/multipart"
	"net/http"
	"time"
)

// DefaultOSCBase is the X5's address on its own Wi-Fi.
const DefaultOSCBase = "http://192.168.42.1"

const (
	oscTimeout       = 10 * time.Second
	reachableTimeout = time.Second
	maxPreviewFrame  = 4 << 20
)

// The only OSC commands Execute will send.
var oscExecutable = map[string]bool{
	"camera.takePicture":  true,
	"camera.startCapture": true,
	"camera.stopCapture":  true,
}

// OSC talks to the camera's documented OSC API over its Wi-Fi.
type OSC struct {
	Base string
	HTTP *http.Client
}

// NewOSC returns a client for the camera at base, such as DefaultOSCBase.
func NewOSC(base string) *OSC { return &OSC{Base: base, HTTP: &http.Client{}} }

// Reachable reports whether the camera answers /osc/info within a second.
func (o *OSC) Reachable(ctx context.Context) bool {
	ctx, cancel := context.WithTimeout(ctx, reachableTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, o.Base+"/osc/info", nil)
	if err != nil {
		return false
	}
	resp, err := o.HTTP.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.StatusCode == http.StatusOK
}

// Info reads /osc/info: the camera's model and serial number. ok is false
// when the camera does not answer within a second.
func (o *OSC) Info(ctx context.Context) (model, serial string, ok bool) {
	ctx, cancel := context.WithTimeout(ctx, reachableTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, o.Base+"/osc/info", nil)
	if err != nil {
		return "", "", false
	}
	resp, err := o.HTTP.Do(req)
	if err != nil {
		return "", "", false
	}
	defer resp.Body.Close()
	var info struct {
		Model        string `json:"model"`
		SerialNumber string `json:"serialNumber"`
	}
	if resp.StatusCode != http.StatusOK || json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(&info) != nil {
		return "", "", false
	}
	return info.Model, info.SerialNumber, true
}

type oscReply struct {
	State   string          `json:"state"`
	Results json.RawMessage `json:"results"`
	Error   *struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

func (o *OSC) execute(ctx context.Context, name string, params any) (oscReply, error) {
	ctx, cancel := context.WithTimeout(ctx, oscTimeout)
	defer cancel()
	body := map[string]any{"name": name}
	if params != nil {
		body["parameters"] = params
	}
	raw, err := json.Marshal(body)
	if err != nil {
		return oscReply{}, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, o.Base+"/osc/commands/execute", bytes.NewReader(raw))
	if err != nil {
		return oscReply{}, err
	}
	req.Header.Set("Content-Type", "application/json;charset=utf-8")
	resp, err := o.HTTP.Do(req)
	if err != nil {
		return oscReply{}, fmt.Errorf("%w: %v", ErrUnreachable, err)
	}
	defer resp.Body.Close()
	var r oscReply
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&r); err != nil {
		return oscReply{}, fmt.Errorf("insta360: %s: reply: %v", name, err)
	}
	if r.State == "error" || r.Error != nil {
		code := "unknown"
		if r.Error != nil {
			code = r.Error.Code
		}
		return r, fmt.Errorf("%w: %s: %s", ErrRejected, name, code)
	}
	return r, nil
}

// Options reads camera options by name.
func (o *OSC) Options(ctx context.Context, names []string) (map[string]json.RawMessage, error) {
	r, err := o.execute(ctx, "camera.getOptions", map[string]any{"optionNames": names})
	if err != nil {
		return nil, err
	}
	var res struct {
		Options map[string]json.RawMessage `json:"options"`
	}
	if err := json.Unmarshal(r.Results, &res); err != nil {
		return nil, fmt.Errorf("insta360: getOptions results: %v", err)
	}
	return res.Options, nil
}

// SetOption sets one camera option.
func (o *OSC) SetOption(ctx context.Context, name string, value any) error {
	_, err := o.execute(ctx, "camera.setOptions", map[string]any{"options": map[string]any{name: value}})
	return err
}

// Execute runs a capture command. It returns once the camera accepts it.
func (o *OSC) Execute(ctx context.Context, name string) error {
	if !oscExecutable[name] {
		return fmt.Errorf("%w: %s", ErrNotAllowed, name)
	}
	_, err := o.execute(ctx, name, nil)
	return err
}

// Preview streams the live preview, calling frame with each JPEG until ctx
// ends or the stream does.
func (o *OSC) Preview(ctx context.Context, frame func(jpeg []byte)) error {
	raw, _ := json.Marshal(map[string]string{"name": "camera.getLivePreview"})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, o.Base+"/osc/commands/execute", bytes.NewReader(raw))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json;charset=utf-8")
	resp, err := o.HTTP.Do(req)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrUnreachable, err)
	}
	defer resp.Body.Close()
	_, params, err := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if err != nil || params["boundary"] == "" {
		return fmt.Errorf("insta360: live preview is not a multipart stream")
	}
	mr := multipart.NewReader(resp.Body, params["boundary"])
	for {
		part, err := mr.NextPart()
		if err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return err
		}
		jpeg, err := io.ReadAll(io.LimitReader(part, maxPreviewFrame))
		if err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return err
		}
		if len(jpeg) > 0 {
			frame(jpeg)
		}
	}
}
