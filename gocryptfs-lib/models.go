package main

/*
#include "shim.h"
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"

	"github.com/adrianm/imagethat/core/models"
	"github.com/adrianm/imagethat/core/xfer"
)

// --- Optional AI models ---------------------------------------------------------
//
// The host passes the folder models are kept in. Nothing is fetched until
// GocryptfsModelDownload is called, which the host does only when the user asks.

const (
	// rcNoSpace: the disk doesn't have room for the model.
	rcNoSpace = -20
	// rcBadDownload: a file didn't match its checksum and was deleted.
	rcBadDownload = -21
	// rcGone: the host no longer has the file.
	rcGone = -22
	// rcUnknownModel: this build doesn't know the model.
	rcUnknownModel = -23
)

func modelRC(err error) C.int {
	switch {
	case err == nil:
		return rcOK
	case errors.Is(err, context.Canceled):
		return rcCancelled
	case errors.Is(err, models.ErrNoSpace):
		return rcNoSpace
	case errors.Is(err, models.ErrChecksum):
		return rcBadDownload
	case errors.Is(err, models.ErrGone):
		return rcGone
	case errors.Is(err, models.ErrUnknownModel):
		return rcUnknownModel
	}
	return rcBackend
}

// GocryptfsModelsStatus lists the models this build knows and what is on disk
// for each, as JSON to free(): [{"id", "name", "does", "license",
// "licenseURL", "source", "bytes", "installed", "onDisk", ...}]. It makes no
// network request.
//
//export GocryptfsModelsStatus
func GocryptfsModelsStatus(dir *C.char) *C.char {
	b, err := json.Marshal((&models.Store{Dir: C.GoString(dir)}).Status())
	if err != nil {
		return nil
	}
	return C.CString(string(b))
}

// GocryptfsModelDownload fetches a model, resuming an earlier attempt. It
// blocks: poll GocryptfsJobProgress (bytes for the whole model) and
// GocryptfsJobPhase (1 while a file is checked), and cancel with
// GocryptfsJobCancel. What was fetched is kept after a cancel or a failure.
//
//export GocryptfsModelDownload
func GocryptfsModelDownload(jobID C.int, dir, id *C.char) C.int {
	j := getJob(jobID)
	if j == nil {
		return rcNoConfig
	}
	j.progress.Reset()
	s := &models.Store{Dir: C.GoString(dir)}
	return modelRC(s.Download(j.ctx, C.GoString(id), models.Progress{
		Bytes: j.progress.Set,
		Checking: func(on bool) {
			if on {
				j.progress.SetPhase(xfer.PhaseVerify)
			} else {
				j.progress.SetPhase(xfer.PhaseCopy)
			}
		},
	}))
}

// GocryptfsModelRemove deletes everything kept for a model.
//
//export GocryptfsModelRemove
func GocryptfsModelRemove(dir, id *C.char) C.int {
	return modelRC((&models.Store{Dir: C.GoString(dir)}).Remove(C.GoString(id)))
}

// GocryptfsModelPath is the path of an installed model's file with the given
// role ("diffusion", "llm", "vae"), to free(); NULL when it isn't installed.
//
//export GocryptfsModelPath
func GocryptfsModelPath(dir, id, role *C.char) *C.char {
	p, err := (&models.Store{Dir: C.GoString(dir)}).Path(C.GoString(id), C.GoString(role))
	if err != nil {
		return nil
	}
	return C.CString(p)
}
