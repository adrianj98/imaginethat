package remote

import (
	"errors"
	"net/http"
	"testing"

	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

func TestStatusRefusals(t *testing.T) {
	for code, refused := range map[int]bool{400: true, 413: true, 408: false, 429: false, 500: false, 503: false} {
		err := status(&http.Response{StatusCode: code}, "read", "x")
		if got := errors.Is(err, xfer.ErrRefused); got != refused {
			t.Errorf("HTTP %d: refused = %v, want %v", code, got, refused)
		}
	}
}

// A server from before client-decrypt writes (v0.6.0) has GET on the raw file
// path but no PUT, so Go's mux answers a write with 405. That is a server that
// can't take changes, not a storage fault.
func TestStatusServerCantWrite(t *testing.T) {
	err := status(&http.Response{StatusCode: http.StatusMethodNotAllowed}, "write", "x")
	if !errors.Is(err, ErrServerCantWrite) {
		t.Fatalf("405 = %v, want ErrServerCantWrite", err)
	}
	if !errors.Is(err, vault.ErrReadOnlyBackend) {
		t.Fatalf("405 = %v, want it to count as a read-only backend", err)
	}
}
