# Pluggable sources: Go plumbing, one Swift UI

Mac app. Replaces `2026-11-09-add-source-design.md`.

## Goal

Every file source is added and used the same way in the UI. Each source is custom Go behind a small contract, and a vault can sit on top of any source that offers storage. A new source, such as an Insta360 X5 or a GoPro, needs Go code and no Swift.

## Decisions

| Decision | Choice |
|---|---|
| Plumbing | All in Go under `core/`. Swift is UI only (rule in `CLAUDE.md`) |
| Migration | Everything moves in one change. This is the user's explicit exception to the no-rewrite rule, for this work |
| Compatibility | App settings do not carry over. Saved folders, servers and the Drive connection reset, and the user adds them again |
| Not affected | Vault files, saved vault passwords, Android, the web server |
| Rules still in force | Keychain + LAContext for Touch ID passwords. Decrypted vault content never reaches disk |
| Pluggable means | Built-in Go modules, not installable plugins |
| Sidebar | Grouped by type. A section appears only when it has items. One Add Source button |
| Folders | Stay listed once added and are remembered |

## Layers

```mermaid
flowchart TD
  UI[Swift UI] --> B[Bridge: handles and JSON]
  B --> M[core/source Manager]
  M --> V[Vault layer]
  V --> T[Source types: folder, drive, server]
  M --> T
```

## Contract

A new package, `core/source`, holds the contract. Everything behind it is custom to each source: connecting, sign-in, caching, retry and resume.

```go
// A Type is one kind of source. Types are registered in one list.
type Type interface {
    Info() TypeInfo // ID, display name, icon, sidebar section
    Fields() []Field
    Connect(ctx context.Context, cfg Config, host Host) (Source, error)
}

// A Source is one connected place. Required of every source.
type Source interface {
    List(ctx context.Context, path string) ([]Entry, error)
    Open(ctx context.Context, path string) (xfer.Source, error) // ReadAt, Close, Size
    Close() error
}

// Optional capabilities, discovered by type assertion.
type Writer interface {
    Create(ctx context.Context, path string) (io.WriteCloser, error)
    Mkdir(ctx context.Context, path string) error
    Delete(ctx context.Context, path string) error
    Rename(ctx context.Context, from, to string) error
}
type VaultStorage interface {
    VaultFS(root string) (vault.VFS, error)
}
type Actions interface {
    Actions(ctx context.Context) ([]Action, error)
    Run(ctx context.Context, id string, args map[string]string) error
}

// Host is what the app supplies to Go.
type Host interface {
    SecretGet(key string) (string, error)
    SecretSet(key, value string) error
    SecretDelete(key string) error
    OpenURL(url string) // for sign-in
}
```

`Field` has an ID, label and kind: `text`, `password`, `folder` (the file picker) or `signin`. One generic Swift screen draws them.

`Entry` has a name, size, modification time, kind (`image`, `video`, `dir` or `other`), a `ContentType` for playback, and `VaultRoot`. Go decides which files count as media, so `SupportedFormats` moves to Go. `ContentType` lets a source report MP4 for a file with an unusual extension, which the X5's `.insv` needs.

## Vault layer

A vault is a `Source` wrapped around another `Source`.

- When a `Source` implements `VaultStorage`, the Manager sets `VaultRoot` on any directory holding `gocryptfs.conf`.
- `Unlock` opens a `vault.Session` over `VaultFS` and returns a `Source`. It implements `Writer` when the underlying storage is a `vault.WriteVFS`, so a read-only source gives a read-only vault.
- Decrypted reads stay in memory, as they do today.
- **Server-decrypt servers** do not offer `VaultStorage`. That source decrypts through the server itself and appears as ordinary folders.

"Encrypted Vault" is not a source type. Opening a folder that is a vault offers to unlock it. ⇧⌘O opens the same folder picker.

## Source types in this change

| Type | Section | Fields | Capabilities | Built on |
|---|---|---|---|---|
| `folder` | folders | Folder | Writer, VaultStorage | `core/localfs`, `vault.LocalFS` |
| `drive` | googleDrive | Client ID, secret, sign-in | Writer, VaultStorage | `core/drive`, `cachefs` |
| `server` | servers | Address, access password | Writer, VaultStorage when client-decrypt | `core/remote` |

A second Drive account is out of scope, so `drive` reports that it cannot be added while connected.

## Manager

`core/source.Manager` owns:

- The registry.
- Saved sources in `sources.json` in the app support folder: ID, type, name and non-secret config. Secrets go through `Host`.
- Open handles, unlock state and sidebar data.
- Restoring at launch. Every saved source gets a row without being opened or unlocked, then the last location opens. Launch never triggers more than one unlock.
- Removal, which forgets the entry and releases any vault held open. It never deletes files.

Drive tokens and server access passwords move into the Keychain adapter. The Drive refresh token is in app settings today.

## Copying

A new Go batch runner in `core/source` copies from any `Source` to any `Writer`, including a vault. It is built on `core/xfer` and owns batches, retries, resume, cancel, and the existing rule for files already at the destination: same name and size is skipped, same name and a different size fails. `TransferCenter`'s logic moves here, and the Copies window only draws progress.

A copy into a vault encrypts as it streams through `Session.CopyIn`, so no plaintext copy lands on the Mac. Vault-to-vault and vault-to-plain copies read decrypted data into memory only.

## Bridge

`gocryptfs-lib` gains exports prefixed `Source`. Swift holds opaque integer handles. Lists, fields, actions and sidebar data pass as JSON, and file data passes as buffers. Go reaches Swift through registered C callbacks for `Host` and for events: progress, sidebar changes, and source state. Exports with no remaining caller are removed in the last step.

## What stays in Swift

| Swift | Role |
|---|---|
| SwiftUI views and `NSOpenPanel` | The UI, drawn from Go data |
| One `GoSource` class | The single `MediaSource`, forwarding to the bridge |
| `KeychainManager`, `PasswordStore` | The `Host` secret adapter, unchanged, so saved vault passwords keep working |
| `EncryptedResourceLoader` | Feeds AVFoundation from Go reads, using `ContentType` |
| `thumb.Decoder` adapter | Image and video frame decoding, because Go has no HEVC decoder |

`VisionAnalysisService` and `ImageEditingPipeline` rely on Apple frameworks and are not source plumbing, so they stay and are out of scope.

`NSLocalNetworkUsageDescription` is added to `Info.plist`, because macOS prompts when Go connects to a local address.

## Removed from Swift

`FolderSource`, `VaultSource`, `DriveVaultSource`, `GoogleDriveSource`, `RemoteVaultSource`, `GoogleDriveService`, `RemoteServerClient`, `GocryptfsTransfer`, the logic in `TransferCenter`, `AddServerSheet`, `GoogleDriveSetupView`, and the source-specific state and branches in `AppState` and `SidebarView`.

## UI

- **Add Source:** a button at the bottom of the sidebar opens a sheet listing the registered types. Choosing one shows the generic setup screen for its fields.
- **Sidebar:** sections follow the order set by each type's `TypeInfo`. Vault rows show `lock.shield` until unlocked. Root rows get Remove from Sidebar. Favorites are unchanged.
- **Menu commands:** ⌘O, ⇧⌘O and ⌘K stay and open the matching setup directly.
- **Actions:** a source with `Actions` gets a generic button row in the browser. Nothing in this change implements it, and it exists so the X5 needs no Swift.

## Errors

Every source maps failures onto `core/errcode` codes, and Swift shows one message style for each code. Setup errors appear on the setup screen. A source that is offline stays listed and dimmed, and clicking it explains why. During a copy, a source that disappears shows as waiting and resumes through `core/xfer`.

## Testing

| Check | How |
|---|---|
| Contract | One Go test suite run against every source type, using fake Drive and server backends |
| Vaults on any source | Open, read, write and rename a vault over each source with `VaultStorage` |
| Existing vaults | The fixtures in `core/vault/testdata` still open and read correctly |
| Decrypted data off disk | A test that watches temp and cache folders during reads and copies into and out of a vault |
| Manager | Saved sources round-trip, restore opens nothing but the last location, removal releases vaults and touches no files |
| Copies | Retry, resume, cancel, skip on same size, fail on different size |
| No regressions | `core-test`, `golib-test` and `web-test`, plus `make test-logic` updated for the new structure |
| Real app | Add each source, unlock with Touch ID, play video, copy into a vault, relaunch |

## Done means

- A new source type is one Go module and one line in the registry, with no Swift.
- Every feature that worked through the old sources works through the new ones: browse, thumbnails, video playback, write, rename, delete, copy, resume, and vaults on folders, Drive and client-decrypt servers.
- The Swift files listed under Removed are gone.
- All the tests above pass.

## Out of scope

The X5 and GoPro modules, the X5 control panel, Android and web client changes, and installable plugins.
