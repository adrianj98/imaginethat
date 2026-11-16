package transfer

import (
	"context"
	"io"
	"path"

	"github.com/adrianm/imagethat/core/remote"
	"github.com/adrianm/imagethat/core/xfer"
)

type serverDest struct{ v *remote.PlainVault }

// ServerDest writes into a vault on a server-decrypt server, which encrypts
// on its side.
func ServerDest(v *remote.PlainVault) Dest { return serverDest{v} }

func (d serverDest) Put(ctx context.Context, p string, r io.Reader) (int64, error) {
	dir, name, err := splitPath(p)
	if err != nil {
		return 0, err
	}
	return d.v.Upload(ctx, dir, name, ctxReader{ctx, r})
}

func (d serverDest) Open(p string) xfer.Opener { return d.v.Opener(path.Clean(p)) }

func (d serverDest) Size(ctx context.Context, p string) (int64, error) { return d.v.FileSize(ctx, p) }

func (d serverDest) Remove(ctx context.Context, p string) error { return d.v.Remove(ctx, p) }
