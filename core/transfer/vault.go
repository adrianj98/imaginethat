package transfer

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"

	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

type vaultDest struct{ s *vault.Session }

// VaultDest writes into a vault, encrypting as it streams.
func VaultDest(s *vault.Session) Dest { return vaultDest{s} }

func (d vaultDest) Put(ctx context.Context, path string, r io.Reader) (int64, error) {
	n, err := d.s.CreateContext(ctx, path, r)
	if errors.Is(err, vault.ErrExists) {
		err = fmt.Errorf("%w: %w", fs.ErrExist, err)
	}
	return n, err
}

func (d vaultDest) Open(path string) xfer.Opener { return d.s.Opener(path) }

func (d vaultDest) Size(_ context.Context, path string) (int64, error) {
	n, err := d.s.FileSize(path)
	if errors.Is(err, vault.ErrNotFound) {
		err = fmt.Errorf("%w: %w", fs.ErrNotExist, err)
	}
	return n, err
}

func (d vaultDest) Remove(_ context.Context, path string) error { return d.s.Remove(path) }
