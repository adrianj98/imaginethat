package main

/*
#include <stdint.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sync"

	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/remote"
	"github.com/adrianm/imagethat/core/transfer"
	"github.com/adrianm/imagethat/core/xfer"
)

// copyEnd is one side of a copy, as the app describes it in JSON:
//
//	{"kind":"file","path":"/abs/photo.jpg"}                       source only
//	{"kind":"dir","root":"/abs/folder","path":"a/b.jpg"}          destination only
//	{"kind":"vault","session":3,"path":"a/b.jpg"}                 either
//	{"kind":"drive","handle":2,"fileID":"..."}                    source
//	{"kind":"drive","handle":2,"rootID":"...","path":"a/b.jpg"}   destination
//	{"kind":"server","handle":1,"vaultID":"...","path":"a/b.jpg"} either; needs GocryptfsServerUnlock
type copyEnd struct {
	Kind    string `json:"kind"`
	Path    string `json:"path"`
	Root    string `json:"root"`
	Session int    `json:"session"`
	Handle  int    `json:"handle"`
	FileID  string `json:"fileID"`
	RootID  string `json:"rootID"`
	VaultID string `json:"vaultID"`
}

// errSpec means a copy description that names nothing usable.
var errSpec = errors.New("copy: bad source or destination")

func parseEnd(spec string) (copyEnd, error) {
	var e copyEnd
	if err := json.Unmarshal([]byte(spec), &e); err != nil {
		return e, fmt.Errorf("%w: %v", errSpec, err)
	}
	return e, nil
}

func (e copyEnd) source() (xfer.Opener, error) {
	switch e.Kind {
	case "file":
		return xfer.OpenFile(e.Path), nil
	case "vault":
		if s := getSession(C.int(e.Session)); s != nil {
			return s.s.Opener(e.Path), nil
		}
	case "drive":
		if d, ok := drives.get(C.int(e.Handle)); ok && e.FileID != "" {
			return transfer.DriveOpener(d.c, e.FileID), nil
		}
	case "server":
		if v := plainVault(C.int(e.Handle), e.VaultID); v != nil {
			return v.Opener(e.Path), nil
		}
		return nil, remote.ErrLocked
	}
	return nil, fmt.Errorf("%w: source %+v", errSpec, e)
}

// dest returns the destination, and what to do after a copy landed there.
func (e copyEnd) dest() (transfer.Dest, func(), error) {
	switch e.Kind {
	case "dir":
		if e.Root != "" {
			return transfer.LocalDest(e.Root), func() {}, nil
		}
	case "vault":
		if s := getSession(C.int(e.Session)); s != nil {
			return transfer.VaultDest(s.s), func() {
				s.dropFile(e.Path)
				s.invalidateThumb(e.Path)
			}, nil
		}
	case "drive":
		if d, ok := drives.get(C.int(e.Handle)); ok && e.RootID != "" {
			return transfer.DriveDest(d.c, e.RootID), func() {}, nil
		}
	case "server":
		if v := plainVault(C.int(e.Handle), e.VaultID); v != nil {
			return transfer.ServerDest(v), func() {}, nil
		}
		return nil, nil, remote.ErrLocked
	}
	return nil, nil, fmt.Errorf("%w: destination %+v", errSpec, e)
}

// GocryptfsCopy copies one file from srcSpec to dstSpec (JSON, see copyEnd),
// retrying through network trouble and checking the copy against its
// source. Returns 0 when copied, 1 when an identical file was already there
// and was left alone, or a negative code: rcConflict, rcMismatch,
// rcCancelled, rcLocked (a server vault not unlocked), rcCrypto (a bad
// spec), ... Blocks until done.
//
//export GocryptfsCopy
func GocryptfsCopy(jobID C.int, srcSpec, dstSpec *C.char) C.int {
	j := getJob(jobID)
	if j == nil {
		return rcNoConfig
	}
	src, err := parseEnd(C.GoString(srcSpec))
	if err != nil {
		return copyRC(err)
	}
	dst, err := parseEnd(C.GoString(dstSpec))
	if err != nil {
		return copyRC(err)
	}
	open, err := src.source()
	if err != nil {
		return copyRC(err)
	}
	d, landed, err := dst.dest()
	if err != nil {
		return copyRC(err)
	}
	res, err := transfer.Copy(j.ctx, d, dst.Path, open, j.options())
	if err != nil {
		return copyRC(err)
	}
	if res.Skipped {
		return 1
	}
	landed()
	return 0
}

// copyRC is a copy's error as a code.
func copyRC(err error) C.int {
	switch {
	case errors.Is(err, errSpec):
		return rcCrypto
	case errors.Is(err, context.Canceled):
		return rcCancelled
	case errors.Is(err, transfer.ErrMismatch):
		return rcMismatch
	case errors.Is(err, transfer.ErrConflict):
		return rcConflict
	case errors.Is(err, xfer.ErrSourceChanged):
		return rcSourceChanged
	}
	switch errcode.Code(err) {
	case errcode.Locked:
		return rcLocked
	case errcode.Auth, errcode.NotConnected:
		return rcAuth
	case errcode.Forbidden:
		return rcForbidden
	case errcode.NotFound:
		return rcWrongPassword // -2, "not found" in the write and copy calls
	case errcode.Exists:
		return rcExists
	case errcode.InvalidPath:
		return rcCrypto
	}
	return rcBackend
}

// GocryptfsJobPhase is what the job's copy is doing: 0 copying, 1 checking
// the copy against its source, -1 for an unknown job.
//
//export GocryptfsJobPhase
func GocryptfsJobPhase(jobID C.int) C.int {
	j := getJob(jobID)
	if j == nil {
		return -1
	}
	return C.int(j.progress.Phase())
}

type plainKey struct {
	server  C.int
	vaultID string
}

var (
	plainVaults   = map[plainKey]*remote.PlainVault{}
	plainVaultsMu sync.Mutex
)

func plainVault(server C.int, vaultID string) *remote.PlainVault {
	plainVaultsMu.Lock()
	defer plainVaultsMu.Unlock()
	return plainVaults[plainKey{server, vaultID}]
}

// GocryptfsServerUnlock unlocks a vault on a server-decrypt server for
// copies ({"kind":"server",...}). The password is sent to the server, which
// is what that mode means, and kept in memory to unlock again when the
// server locks an idle session. Returns 0 or a code (rcWrongPassword, ...).
//
//export GocryptfsServerUnlock
func GocryptfsServerUnlock(h C.int, vaultID, password *C.char) C.int {
	c, ctx, ok := serverHandle(h)
	if !ok {
		return rcNoConfig
	}
	id := C.GoString(vaultID)
	v, err := c.UnlockVault(ctx, id, C.GoString(password))
	if err != nil {
		return codeRC(err)
	}
	plainVaultsMu.Lock()
	plainVaults[plainKey{h, id}] = v
	plainVaultsMu.Unlock()
	return rcOK
}

// GocryptfsServerLock locks a server-decrypt vault unlocked with
// GocryptfsServerUnlock, on the server and here, and forgets its password.
// Returns 0, also when it was not unlocked.
//
//export GocryptfsServerLock
func GocryptfsServerLock(h C.int, vaultID *C.char) C.int {
	key := plainKey{h, C.GoString(vaultID)}
	plainVaultsMu.Lock()
	v := plainVaults[key]
	delete(plainVaults, key)
	plainVaultsMu.Unlock()
	if v != nil {
		_ = v.Lock(context.Background())
	}
	return rcOK
}

// lockServerVaults locks every vault unlocked on server handle h, for when
// the handle is freed.
func lockServerVaults(h C.int) {
	plainVaultsMu.Lock()
	var mine []*remote.PlainVault
	for k, v := range plainVaults {
		if k.server == h {
			mine = append(mine, v)
			delete(plainVaults, k)
		}
	}
	plainVaultsMu.Unlock()
	for _, v := range mine {
		_ = v.Lock(context.Background())
	}
}
