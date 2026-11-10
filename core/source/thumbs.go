package source

import (
	"context"
	"fmt"
	"io"
	"path/filepath"
	"sync"

	"github.com/adrianm/imagethat/core/cache"
	"github.com/adrianm/imagethat/core/thumb"
	"github.com/adrianm/imagethat/core/vault"
)

// thumbDirName is where vault previews persist, under the Manager's folder.
// Each is sealed with its vault's key, so the folder reads as noise without
// the password.
const thumbDirName = "thumbnails"

type thumbState struct {
	mu      sync.Mutex
	decoder thumb.Decoder
	svcs    map[string]*thumb.Service // by source ID
}

// SetDecoder sets what renders the formats Go cannot (HEIC, RAW, video
// frames). Call it once at startup, before any thumbnail is requested.
func (m *Manager) SetDecoder(d thumb.Decoder) {
	m.thumbs.mu.Lock()
	m.thumbs.decoder = d
	m.thumbs.mu.Unlock()
}

// Thumbnail returns a JPEG preview of path in the source, at most maxEdge on
// its longest side. A vault keeps its previews on disk, sealed by the vault's
// session; every other source keeps them in memory only. A source with a
// Thumbnailer is asked first. thumb.ErrNoPreview means the file has no preview
// that Go can make; the app renders one and the Manager does not store it.
func (m *Manager) Thumbnail(ctx context.Context, sourceID, p string, maxEdge int) ([]byte, error) {
	s, err := m.Open(ctx, sourceID)
	if err != nil {
		return nil, err
	}
	if sess, ok := s.(interface{ session() *vault.Session }); ok {
		svc, err := m.thumbService(sourceID, func() (thumb.Reader, thumb.Options) {
			opts := thumb.Options{Disk: cache.SharedThumbDisk(filepath.Join(m.dir, thumbDirName), 0), Sealer: sess.session()}
			return thumb.SessionReader{S: sess.session()}, opts
		}, m.vaultThumbKey(sourceID))
		if err != nil {
			return nil, err
		}
		return svc.Get(ctx, p, maxEdge)
	}
	if t, ok := s.(Thumbnailer); ok {
		return t.Thumbnail(ctx, p, maxEdge)
	}
	svc, err := m.thumbService(sourceID, func() (thumb.Reader, thumb.Options) {
		return sourceReader{s}, thumb.Options{}
	}, sourceID)
	if err != nil {
		return nil, err
	}
	return svc.Get(ctx, p, maxEdge)
}

// vaultThumbKey names a vault's previews so they survive relaunch: the saved
// source it is on and the folder it is in, never the per-unlock vault ID.
func (m *Manager) vaultThumbKey(id string) string {
	m.mu.Lock()
	defer m.mu.Unlock()
	if v, ok := m.vaults[id]; ok {
		return fmt.Sprintf("vault:%s:%s", v.parent, cleanRoot(v.root))
	}
	return id
}

// thumbService returns the service for sourceID, making it on first use.
func (m *Manager) thumbService(sourceID string, setup func() (thumb.Reader, thumb.Options), key string) (*thumb.Service, error) {
	m.thumbs.mu.Lock()
	defer m.thumbs.mu.Unlock()
	if svc, ok := m.thumbs.svcs[sourceID]; ok {
		return svc, nil
	}
	r, opts := setup()
	opts.Decoder = m.thumbs.decoder
	svc, err := thumb.New(key, r, opts)
	if err != nil {
		return nil, err
	}
	if m.thumbs.svcs == nil {
		m.thumbs.svcs = map[string]*thumb.Service{}
	}
	m.thumbs.svcs[sourceID] = svc
	return svc, nil
}

// closeThumbs closes the thumbnail services of sources that are gone or locked.
func (m *Manager) closeThumbs(sourceIDs []string) {
	m.thumbs.mu.Lock()
	var gone []*thumb.Service
	for _, id := range sourceIDs {
		if svc, ok := m.thumbs.svcs[id]; ok {
			gone = append(gone, svc)
			delete(m.thumbs.svcs, id)
		}
	}
	m.thumbs.mu.Unlock()
	for _, svc := range gone {
		svc.Close()
	}
}

// sourceReader reads a plain source for thumb.Service.
type sourceReader struct{ s Source }

func (r sourceReader) FileSize(p string) (int64, error) {
	f, err := r.s.Open(context.Background(), p)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	return f.Size(), nil
}

func (r sourceReader) ReadFile(p string) ([]byte, error) {
	f, err := r.s.Open(context.Background(), p)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return io.ReadAll(io.NewSectionReader(f, 0, f.Size()))
}

func (r sourceReader) Open(p string) (thumb.File, error) {
	return r.s.Open(context.Background(), p)
}
