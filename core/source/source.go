// Package source is the contract every file source implements: a folder, a
// Google Drive account, a remote server. Everything behind it (connecting,
// sign-in, caching, retry) is private to each source type. Optional
// capabilities are separate interfaces, found by type assertion.
package source

import (
	"context"
	"io"
	"time"

	"github.com/adrianm/imagethat/core/vault"
	"github.com/adrianm/imagethat/core/xfer"
)

// Section is the sidebar group a source type's sources are listed under.
type Section string

const (
	SectionFolders     Section = "folders"
	SectionGoogleDrive Section = "googleDrive"
	SectionServers     Section = "servers"
)

// TypeInfo describes a source type for the Add Source screen and sidebar.
type TypeInfo struct {
	ID, Name, Icon string
	Section        Section
	Order          int // position in the Add Source list, lowest first
	SingleInstance bool
}

// FieldKind says how the setup screen draws a Field.
type FieldKind string

const (
	FieldText     FieldKind = "text"
	FieldPassword FieldKind = "password"
	FieldFolder   FieldKind = "folder" // the file picker
	FieldSignIn   FieldKind = "signin"
)

// Field is one input on a source type's setup screen.
type Field struct {
	ID, Label string
	Kind      FieldKind
	Required  bool
}

// Config is the saved setup of one source: the values of its type's Fields.
type Config struct {
	ID     string
	Values map[string]string
}

// Kind is what an Entry is, as far as the browser is concerned.
type Kind string

const (
	KindImage Kind = "image"
	KindVideo Kind = "video"
	KindDir   Kind = "dir"
	KindOther Kind = "other"
)

// Entry is one item in a directory listing.
type Entry struct {
	Name    string
	Size    int64
	ModTime time.Time
	Kind    Kind
	// ContentType is the MIME type to play the file as. A source sets it
	// when the extension is not enough, such as an .insv that is MP4.
	ContentType string
	// VaultRoot marks a directory that holds a gocryptfs vault.
	VaultRoot bool
}

// A Type is one kind of source. Types are registered in one list.
type Type interface {
	Info() TypeInfo
	Fields() []Field
	Connect(ctx context.Context, cfg Config, host Host) (Source, error)
}

// Namer is implemented by a Type that names its saved sources, such as a
// folder by its base name. Others are listed under TypeInfo.Name.
type Namer interface {
	DisplayName(cfg Config) string
}

// Forgetter is implemented by a Type that keeps secrets under keys of its own
// rather than per Field. Remove calls it, so a source added again starts clean.
type Forgetter interface {
	Forget(host Host) error
}

// Availability is implemented by a Type that can tell cheaply, without
// connecting, whether a saved source can be reached now. A Type without it is
// assumed ready.
type Availability interface {
	Available(cfg Config) bool
}

// Normalizer is implemented by a Type whose values have more than one spelling
// of the same thing, such as a relative folder path or a server address
// without a scheme. Normalize returns values in one canonical form; the
// Manager compares them to spot a source added twice.
type Normalizer interface {
	Normalize(values map[string]string) map[string]string
}

// A Source is one connected place. Required of every source. Paths are
// slash-separated and relative to the source's root; "" is the root. A path
// that does not exist yields an error with errcode.Code == errcode.NotFound.
type Source interface {
	List(ctx context.Context, path string) ([]Entry, error)
	Open(ctx context.Context, path string) (xfer.Source, error)
	Close() error
}

// Writer is implemented by sources that can be changed. Create makes any
// missing parent folders of path. Create overwrites an existing file; the old
// content stays until Close commits.
type Writer interface {
	Create(ctx context.Context, path string) (io.WriteCloser, error)
	Mkdir(ctx context.Context, path string) error
	Delete(ctx context.Context, path string) error
	Rename(ctx context.Context, from, to string) error
}

// Aborter is implemented by the writer Create returns, when the write can be
// cancelled. Abort discards what was written and leaves nothing under the
// final name and leaves any existing file as it was; Close still means commit.
// Whichever of Close and Abort runs first decides the outcome; a repeat call
// is safe and returns that first result.
type Aborter interface {
	Abort() error
}

// VaultStorage is implemented by sources that can hold a vault at root.
type VaultStorage interface {
	VaultFS(root string) (vault.VFS, error)
	// VaultKey names the saved password for the vault at root.
	VaultKey(root string) string
}

// Unlocker is implemented by sources that unlock a vault their own way, such
// as a server that decrypts it. Unlock prefers it over VaultStorage.
type Unlocker interface {
	Unlock(ctx context.Context, root, password string) (Source, error)
}

// Cacher is implemented by sources that keep files for offline use.
type Cacher interface {
	Cache(ctx context.Context, path string, opts xfer.Options) error
	IsCached(path string) bool
	Uncache(path string) error
	CachedFractions(path string) [][2]float64
	Prefetch(ctx context.Context, path string, head, tail int64) error
}

// CacheSupport is implemented by a Cacher for which caching may do nothing
// useful, such as a vault on a local disk. CanCache says whether it would keep
// a local copy. A Cacher without it can always cache.
type CacheSupport interface {
	CanCache() bool
}

// Thumbnailer is implemented by sources that can produce a thumbnail more
// cheaply than reading the whole file.
type Thumbnailer interface {
	Thumbnail(ctx context.Context, path string, maxEdge int) ([]byte, error)
}

// Action is a button a source offers, such as "Format card".
type Action struct {
	ID, Label, Icon string
	Enabled         bool
}

// Actions is implemented by sources that offer buttons of their own.
type Actions interface {
	Actions(ctx context.Context) ([]Action, error)
	Run(ctx context.Context, id string, args map[string]string) error
}

// Host is what the app supplies to Go.
type Host interface {
	// SecretGet returns "", nil when no secret is stored under key.
	SecretGet(key string) (string, error)
	SecretSet(key, value string) error
	SecretDelete(key string) error
	OpenURL(url string) // for sign-in
}
