# Pluggable Sources Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move all ImageThat source, vault and copy plumbing into a Go `core/source` package, leaving Swift as one shared UI plus thin adapters.

**Architecture:** Each source type is custom Go behind a small contract. A vault is a `Source` wrapped around any `Source` that offers storage. A `Manager` owns saved sources, handles and copies, and Swift reaches it through one cgo bridge using integer handles and JSON. New Go code lands first and is fully tested. The Swift UI then switches over and the old Swift is deleted.

**Tech Stack:** Go 1.26 (`core`, cgo shim `gocryptfs-lib`), Swift and SwiftUI, AVFoundation.

**Spec:** `docs/superpowers/specs/2026-11-09-pluggable-sources-design.md`

## Global Constraints

- All plumbing is in Go under `core/`. Swift is UI only, plus the adapters listed in the spec.
- Decrypted vault content must never be written to disk. All decrypted data stays in memory.
- Keychain + LAContext stays for Touch ID vault passwords. `KeychainManager` and `PasswordStore` are not rewritten.
- App settings do not carry over. No migration code for saved folders, servers or the Drive connection.
- Existing vault files and saved vault passwords must keep working.
- `core/mobile`, Android and the web server keep working unchanged.
- Each task appends an entry to `aj-log.md` saying what changed and why, and commits it.
- Commit messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Work on a new branch, `pluggable-sources`, created in Task 1 from the current branch. Do not push.
- Don't quit the user's running apps.

**Additions to the spec's contract**, needed to avoid regressions in features the old `MediaSource` already has. All are optional capabilities in the same style:

| Capability | Why |
|---|---|
| `Cacher` | `OfflineCaching`, `cachedRanges` and `prefetch` exist today |
| `Thumbnailer` | Drive's native thumbnails for plain files |
| `VaultStorage.VaultKey` | Saved passwords are found by each transport's existing key |

## Review Focus

1. A vault whose password was saved before this change must unlock without retyping, on a folder, on Drive and on a server. Owned by Task 3 and Task 10.
2. A saved folder on an unplugged disk at launch stays listed as unavailable, and removing it works. Owned by Task 6.
3. Names with spaces, Unicode or leading dots work, and a path containing `..` cannot escape the source root. Owned by Task 2.
4. Removing a source while a copy from it is running cancels the copy cleanly, with no crash and no partial file left under the final name. Owned by Task 7.
5. Adding a folder or server that is already listed selects it and creates no second entry. Owned by Task 6.

---

### Task 1: Contract, registry and contract test suite

**Files:**
- Create: `core/source/source.go`, `core/source/media.go`, `core/source/registry.go`, `core/source/fake_test.go`, `core/source/media_test.go`, `core/source/registry_test.go`
- Create: `core/source/sourcetest/sourcetest.go`
- Modify: `core/Makefile` (add `./source/...` to `test` and `test-short`)

**Interfaces:**
- Produces, in `core/source`:

```go
type Section string // "folders", "googleDrive", "servers"
type TypeInfo struct { ID, Name, Icon string; Section Section; Order int; SingleInstance bool }
type FieldKind string // "text", "password", "folder", "signin"
type Field struct { ID, Label string; Kind FieldKind; Required bool }
type Config struct { ID string; Values map[string]string }
type Kind string // "image", "video", "dir", "other"
type Entry struct { Name string; Size int64; ModTime time.Time; Kind Kind; ContentType string; VaultRoot bool }
type Action struct { ID, Label, Icon string; Enabled bool }
```

Plus `Type`, `Source`, `Writer`, `VaultStorage` and `Actions` exactly as in the spec, and:

```go
type Host interface { SecretGet(key string) (string, error); SecretSet(key, value string) error; SecretDelete(key string) error; OpenURL(url string) }
type VaultStorage interface { VaultFS(root string) (vault.VFS, error); VaultKey(root string) string }
type Cacher interface { Cache(ctx context.Context, path string, opts xfer.Options) error; IsCached(path string) bool; Uncache(path string) error; CachedFractions(path string) [][2]float64; Prefetch(ctx context.Context, path string, head, tail int64) error }
type Thumbnailer interface { Thumbnail(ctx context.Context, path string, maxEdge int) ([]byte, error) }
func Classify(name string) (Kind, string)
func Register(t Type); func Types() []Type; func Lookup(id string) (Type, bool)
```

`sourcetest.Run(t *testing.T, newSource func(t *testing.T) source.Source)` is the shared contract suite.

- [ ] **Step 1: Create the branch**

Run: `git switch -c pluggable-sources`
Expected: `Switched to a new branch 'pluggable-sources'`

- [ ] **Step 2: Write failing tests**

`TestClassify` covers every extension in `ImageThat/Utilities/SupportedFormats.swift`, case-insensitively: `("a.JPG")` gives `image`, `("a.mov")` gives `video` and `video/quicktime`, `("a.txt")` gives `other`. `TestRegistry` asserts `Types()` is sorted by `Order`, `Lookup` finds a registered fake, and registering a duplicate ID panics.

- [ ] **Step 3: Run to verify they fail**

Run: `cd core && go test ./source/...`
Expected: FAIL, undefined symbols.

- [ ] **Step 4: Implement the types, `Classify` and the registry**

Copy the extension lists from `SupportedFormats.swift` into `media.go`.

- [ ] **Step 5: Write `sourcetest.Run`**

Subtests: list root returns seeded entries with correct `Name`, `Size`, `Kind`; `Open` reports the right `Size()`; `ReadAt` at start, middle and past end (`io.EOF`, partial count); listing a missing path returns an error where `errcode.Code(err) == errcode.NotFound`; when the source is a `Writer`, create, list, rename, delete round-trip. The suite seeds through a `Seed(t, src, path, data)` helper that uses `Writer` when present and a `Seeder` interface otherwise.

- [ ] **Step 6: Run `sourcetest` against the in-memory fake**

Run: `cd core && go test ./source/...`
Expected: PASS

- [ ] **Step 7: Commit**

```bash
git add core/source core/Makefile aj-log.md
git commit
```

### Task 2: Folder source

**Files:**
- Create: `core/source/folder/folder.go`, `core/source/folder/folder_test.go`

**Interfaces:**
- Consumes: Task 1 contract.
- Produces: `folder.Type` registered as ID `folder`, section `folders`, one `folder` field with ID `path`. Implements `Writer` and `VaultStorage`. `VaultKey(root)` returns the absolute path of the vault, which is `PasswordStore`'s existing key.

- [ ] **Step 1: Write failing tests**

`sourcetest.Run` against a temp dir, plus: `TestUnicodeAndSpaces` (`"é b.jpg"` lists and reads), `TestHiddenFilesSkipped` (`.DS_Store` absent), `TestTraversalRejected` (`List("../")` and `Open("a/../../x")` return `errcode.InvalidPath`), `TestVaultFSOpensFixture` (`vault.Open(fs, "test-password-123")` on a copy of `core/vault/testdata/vault` lists files), `TestCreateIsAtomic` (a partially written file is invisible until `Close`).

- [ ] **Step 2: Run to verify they fail**

Run: `cd core && go test ./source/folder/...`
Expected: FAIL

- [ ] **Step 3: Implement `folder.go`**

Writes go to a temp name and rename on `Close`, matching today's `FolderSource.writeChunks`. `VaultFS` returns `vault.NewLocalFS(root)`, wrapped with the same network-mount cache selection `localfs.Open` uses when `localfs.IsNetworkMount(root)`.

- [ ] **Step 4: Run to verify they pass**

Run: `cd core && go test ./source/folder/...`
Expected: PASS

- [ ] **Step 5: Commit**

### Task 3: Vault layer

**Files:**
- Create: `core/source/vaultsource.go`, `core/source/vaultsource_test.go`

**Interfaces:**
- Consumes: `VaultStorage`, `vault.Open`, `vault.Session`, Task 1 `Classify`.
- Produces: `func MarkVaultRoots(ctx context.Context, s Source, dir string, entries []Entry) []Entry` and `func Unlock(s Source, root, password string) (Source, error)`. The returned source implements `Writer` only when `VaultFS` returned a `vault.WriteVFS`, and always implements `Cacher` delegating to the `Session`.

- [ ] **Step 1: Write failing tests**

`sourcetest.Run` over a vault created with `vault.Init` on the folder source. Plus: `TestMarkVaultRoots` (directory holding `gocryptfs.conf` gets `VaultRoot: true`, a source without `VaultStorage` gets none), `TestReadOnlyStorageGivesReadOnlyVault` (result does not implement `Writer`), `TestWrongPassword` (`errcode.Code(err) == errcode.WrongPassword`), `TestOpensExistingFixture` (`core/vault/testdata/vault` decrypts to the known file list), `TestSavedPasswordKeyIsStable` (folder `VaultKey` equals the absolute path `PasswordStore` uses today).

- [ ] **Step 2: Run to verify they fail**

Run: `cd core && go test ./source/ -run 'Vault|Mark|ReadOnly|WrongPassword|Fixture|Saved'`
Expected: FAIL

- [ ] **Step 3: Implement `vaultsource.go`**

`Open` wraps `Session.Opener(path)`. `Create` is backed by `Session.Create` through a pipe, so ciphertext streams as it is written.

- [ ] **Step 4: Add a disk-leak test**

`TestNoPlaintextOnDisk` writes known marker bytes through the vault, reads them back, and scans the vault dir and `os.TempDir()` entries created during the test. The marker must appear in none.

- [ ] **Step 5: Run to verify they pass**

Run: `cd core && go test ./source/...`
Expected: PASS

- [ ] **Step 6: Commit**

### Task 4: Google Drive source

**Files:**
- Create: `core/source/drive/drive.go`, `core/source/drive/drive_test.go`

**Interfaces:**
- Consumes: `drive.Client`, `drive.NewVaultFS`, `drive.Flow` for sign-in, `core/drive/drivetest` fake.
- Produces: `drive.Type`, ID `googleDrive`, section `googleDrive`, `SingleInstance: true`. Fields `clientID` (text), `clientSecret` (password), `signin` (signin). Implements `Writer`, `VaultStorage`, `Cacher`, `Thumbnailer`. Stores the refresh token through `Host.SecretSet("googleDrive/refreshToken", ...)`. `VaultKey` returns today's Drive password key, read from `unlockDriveVault` in `AppState.swift`. Paths are slash-separated names under the Drive root, and folder IDs are resolved and cached internally.

- [ ] **Step 1: Write failing tests**

`sourcetest.Run` against `drivetest`. Plus `TestSignInStoresToken` (fake `Host` records the token and `OpenURL` is called), `TestVaultOnDrive` (`source.Unlock` over a drivetest vault lists and reads), `TestDuplicateNamesResolveStably` (two Drive files with one name list as distinct entries with distinct paths), `TestReconnectUsesSavedToken` (no `OpenURL` when a token exists).

- [ ] **Step 2: Run to verify they fail**

Run: `cd core && go test ./source/drive/...`
Expected: FAIL

- [ ] **Step 3: Implement `drive.go`**

Duplicate names get the suffix ` (id)` on the later entry, because Drive allows them and a path must be unique. `Open` returns an `xfer.Source` over `Client.ReadRange`.

- [ ] **Step 4: Run to verify they pass**

Run: `cd core && go test ./source/drive/...`
Expected: PASS

- [ ] **Step 5: Commit**

### Task 5: Server source

**Files:**
- Create: `core/source/server/server.go`, `core/source/server/server_test.go`

**Interfaces:**
- Consumes: `remote.New`, `Client.Info`, `Client.Login`, `Client.Vaults`, `Client.OpenVault`, `Client.OpenVaultCached`, the fake server used in `core/remote/client_test.go`.
- Produces: `server.Type`, ID `server`, section `servers`. Fields `address` (text) and `accessPassword` (password, not required). The root lists one directory per vault. Client-decrypt servers implement `VaultStorage` over `RawFS`, with each vault marked `VaultRoot`. Server-decrypt servers do not offer `VaultStorage`: unlocking goes through the optional `source.Unlocker` below and the result lists as ordinary folders. `VaultKey` returns today's `RemoteLocation.passwordKey` format.

```go
type Unlocker interface { Unlock(ctx context.Context, root, password string) (Source, error) }
```

Add `Unlocker` to `core/source/source.go`. `source.Unlock` prefers it when the source implements it.

- [ ] **Step 1: Write failing tests**

`sourcetest.Run` for both modes. Plus `TestAccessPasswordRequired` (`errcode.Code(err) == errcode.WrongAccessPassword` with no password on a client-decrypt server), `TestServerDecryptHasNoVaultStorage`, `TestVaultKeyMatchesRemoteLocation`, and `TestNormalizesAddress` with the same cases as `AppState.normalizeServerURL`.

- [ ] **Step 2: Run to verify they fail**

Run: `cd core && go test ./source/server/...`
Expected: FAIL

- [ ] **Step 3: Implement `server.go`**

- [ ] **Step 4: Run to verify they pass**

Run: `cd core && go test ./source/server/...`
Expected: PASS

- [ ] **Step 5: Commit**

### Task 6: Manager

**Files:**
- Create: `core/source/manager.go`, `core/source/manager_test.go`

**Interfaces:**
- Consumes: Tasks 1 and 3.
- Produces:

```go
type Saved struct { ID, TypeID, Name string; Config map[string]string }
type Status string // "ready", "offline", "locked", "connecting"
type Row struct { SourceID, Name, Path, Icon string; Section Section; Status Status; Removable bool }
type Event struct { Kind string; SourceID, Job string; Message string }
type TypeView struct { TypeInfo; Fields []Field; CanAdd bool }

func NewManager(dir string, host Host, emit func(Event)) (*Manager, error)
func (m *Manager) Types() []TypeView // TypeInfo, Fields, CanAdd
func (m *Manager) Add(ctx context.Context, typeID string, values map[string]string) (string, error)
func (m *Manager) Restore(ctx context.Context)
func (m *Manager) Rows() []Row
func (m *Manager) Source(id string) (Source, bool)
func (m *Manager) Remove(ctx context.Context, id string) error
func (m *Manager) UnlockVault(ctx context.Context, id, root, password string) (string, error)
func (m *Manager) LockVault(id string) error
func (m *Manager) SetLast(id, path string) error
func (m *Manager) Last() (id, path string)
```

`Add` splits `password`-kind values to `Host.SecretSet("source/<id>/<field>", v)` and everything else to `sources.json`. `sources.json` lives in `dir` and is written by temp file and rename.

- [ ] **Step 1: Write failing tests**

- `TestSavedRoundTrip`: a new manager over the same dir lists the same rows.
- `TestNoSecretsInFile`: `sources.json` does not contain the password value.
- `TestRestoreOpensNothing`: `Connect` is not called for sources until `Source(id)` is used, except the `Last` one.
- `TestRestoreOfflineFolder`: a saved folder whose path is gone has `Status: offline`, and `Remove` succeeds.
- `TestDuplicateAddSelectsExisting`: adding the same folder or server returns the existing ID and leaves one entry.
- `TestSingleInstance`: `Add` fails for a second `SingleInstance` type and `CanAdd` is false.
- `TestRemoveReleasesVaultAndKeepsFiles`: the vault session closes, files still exist, `Host.SecretDelete` is not called for vault passwords.
- `TestRemoveClearsLast`.

- [ ] **Step 2: Run to verify they fail**

Run: `cd core && go test ./source/ -run 'Saved|Secrets|Restore|Duplicate|Single|Remove'`
Expected: FAIL

- [ ] **Step 3: Implement `manager.go`**

- [ ] **Step 4: Run to verify they pass**

Run: `cd core && go test ./source/...`
Expected: PASS

- [ ] **Step 5: Commit**

### Task 7: Copy batches and thumbnails

**Files:**
- Create: `core/source/batch.go`, `core/source/batch_test.go`, `core/source/thumbs.go`, `core/source/thumbs_test.go`

**Interfaces:**
- Consumes: `xfer.NewReader`, `xfer.Options`, `Session.CopyIn`, `thumb.New`, `thumb.Decoder`.
- Produces:

```go
type CopyItem struct { FromSource, FromPath, ToSource, ToPath string }
type ItemState string // "queued", "running", "done", "skipped", "failed", "cancelled"
type BatchItemStatus struct { CopyItem; State ItemState; Done, Total, Retries int64; ErrorCode, Error string }
type BatchStatus struct { ID string; Items []BatchItemStatus; Finished bool }

func (m *Manager) StartCopy(items []CopyItem) (string, error)
func (m *Manager) Batches() []BatchStatus
func (m *Manager) CancelBatch(id string)
func (m *Manager) CancelAll()
func (m *Manager) RetryFailed(id string) error
func (m *Manager) Thumbnail(ctx context.Context, sourceID, path string, maxEdge int) ([]byte, error)
func (m *Manager) SetDecoder(d thumb.Decoder)
```

Items in a batch run one at a time. Destination writes go to a temp name and commit on completion.

- [ ] **Step 1: Write failing tests**

- `TestCopyAcrossSources`: folder to fake writer, bytes match.
- `TestCopyIntoVaultStreams`: no plaintext file appears in the temp dir during the copy.
- `TestResumeAfterTransientError`: a source failing once mid-file completes, `Retries == 1`, content matches.
- `TestSkipSameSize`, `TestFailDifferentSize` (`errcode.Exists`, destination untouched).
- `TestCancelLeavesNoPartial`.
- `TestRetryFailedRunsOnlyFailed`.
- `TestRemoveSourceDuringCopy`: `Remove` during a blocked read ends the item as `cancelled`, leaves no file under the final name, and the race detector stays clean.
- `TestThumbnailerPreferred`: a `Thumbnailer` source is used before the decoder.
- `TestVaultThumbnailStaysSealed`: disk tier output contains no marker bytes.

- [ ] **Step 2: Run to verify they fail**

Run: `cd core && go test -race ./source/ -run 'Copy|Resume|Skip|Fail|Cancel|Retry|Thumb'`
Expected: FAIL

- [ ] **Step 3: Implement `batch.go` and `thumbs.go`**

Vault destinations call `Session.CopyIn` directly with the opener. Other writers stream through `xfer.NewReader`. `Remove` cancels the affected items' contexts before closing the source. Thumbnails use a `thumb.Service` per source, with the disk tier only for vaults, sealed by the session, matching today's `GocryptfsThumbConfigure`.

- [ ] **Step 4: Run to verify they pass**

Run: `cd core && go test -race ./source/...`
Expected: PASS

- [ ] **Step 5: Commit**

### Task 8: Bridge exports

**Files:**
- Create: `gocryptfs-lib/source.go`, `gocryptfs-lib/source_test.go`
- Modify: `gocryptfs-lib/shim.h`, `CLibGocryptfs/libgocryptfs.h`, `gocryptfs-lib/ctest/api_test.c`, `gocryptfs-lib/main.go` (blank-import the three source types so they register)

**Interfaces:**
- Consumes: `source.Manager`.
- Produces these C exports. Strings are UTF-8, and every returned `char*` is freed with `SourceFree`. All JSON results are `{"ok":...}` or `{"error":"<code>: <message>"}`, in the existing `errcode` prefix style.

```c
int SourceManagerInit(const char* dir, SourceHost host);
char* SourceTypes(void);
char* SourceAdd(const char* typeID, const char* valuesJSON);
char* SourceRows(void);
char* SourceRemove(const char* id);
char* SourceList(const char* id, const char* path);
int64_t SourceOpen(const char* id, const char* path, char** err);
int64_t SourceReadAt(int64_t file, int64_t off, void* buf, int64_t n, char** err);
int64_t SourceFileSize(int64_t file);
void SourceCloseFile(int64_t file);
char* SourceUnlock(const char* id, const char* root, const char* password);
char* SourceLock(const char* id);
char* SourceMkdir(const char* id, const char* path);
char* SourceDelete(const char* id, const char* path);
char* SourceRename(const char* id, const char* from, const char* to);
int64_t SourceCreate(const char* id, const char* path, char** err);
int64_t SourceWrite(int64_t w, const void* buf, int64_t n, char** err);
char* SourceCommit(int64_t w);
void SourceAbort(int64_t w);
DecryptResult SourceThumbnail(const char* id, const char* path, int maxEdge);
char* SourceCopyStart(const char* itemsJSON);
char* SourceBatches(void);
void SourceBatchCancel(const char* id);
void SourceCancelAll(void);
char* SourceRetryFailed(const char* id);
char* SourceCacheStart(const char* id, const char* path);
char* SourceCachedRanges(const char* id, const char* path);
char* SourceUncache(const char* id, const char* path);
char* SourcePrefetch(const char* id, const char* path, int64_t head, int64_t tail);
char* SourceActions(const char* id);
char* SourceRunAction(const char* id, const char* action, const char* argsJSON);
char* SourceSetLast(const char* id, const char* path);
char* SourceLast(void);
void SourceFree(char* s);
```

`SourceHost` is a struct of function pointers: `secretGet`, `secretSet`, `secretDelete`, `openURL`, `emit`, `decodeImage`, `decodeVideo`, following the `VFS*Fn` callback style in `shim.h`. Secret callbacks must be safe to call from a Go thread and may block for Touch ID.

- [ ] **Step 1: Write the failing C test**

Add to `api_test.c`, after initialising with a stub host: add a folder pointing at the fixture, list it, confirm `VaultRoot`, unlock with `test-password-123`, read a known file by range, check the rows JSON, remove the source, and scan as the existing leak check does.

- [ ] **Step 2: Run to verify it fails**

Run: `make golib-test`
Expected: FAIL at link, undefined `SourceManagerInit`.

- [ ] **Step 3: Implement `source.go` and the header entries**

Use a handle table like `getSession` for files and writers.

- [ ] **Step 4: Run all engine tests**

Run: `make core-test && make golib-test`
Expected: both pass.

- [ ] **Step 5: Commit**

### Task 9: Swift bridge and `GoSource`

**Files:**
- Create: `ImageThat/Services/SourceBridge.swift`, `ImageThat/Models/GoSource.swift`
- Modify: `Tests/IntegrationTest.swift`

**Interfaces:**
- Consumes: Task 8 exports.
- Produces: `SourceBridge.shared` with one typed async method per export, throwing `SourceError(code:message:)`, and these models decoded from JSON: `SourceTypeView`, `SourceRow`, `SourceEntry`, `BatchStatus`, `SourceAction`. Published state: `rows`, `batches`, updated from `emit`.
- `public final class GoSource: WritableMediaSource, OfflineCaching` with `init(sourceID: String, name: String, currentPath: String = "")`.

- [ ] **Step 1: Write failing tests in `Tests/IntegrationTest.swift`**

New checks using a stub host and the `Tests/fixtures` folder and vault: `GoSource` lists a fixture folder, `listSubdirectories` returns its directories, `readChunks` matches file bytes, `writeChunks` then `deleteItem` round-trip, and a vault unlocks and reads.

- [ ] **Step 2: Run to verify they fail**

Run: `make test-logic`
Expected: compile failure, `GoSource` not found.

- [ ] **Step 3: Implement `SourceBridge` and `GoSource`**

`MediaItem.url` uses the scheme `imagethat-source://<sourceID>/<path>`, and `mediaType` comes from the entry's `Kind`. `saveImage` writes through `SourceCreate`, so edited images keep working. `canCache` is true when `SourceCachedRanges` does not return `unsupported`. `createPlayerItem` is finished in Task 10.

- [ ] **Step 4: Run to verify they pass**

Run: `make test-logic`
Expected: the new checks pass, existing ones still pass.

- [ ] **Step 5: Commit**

### Task 10: Swift adapters

**Files:**
- Create: `ImageThat/Services/SourceHostAdapter.swift`, `ImageThat/Services/ThumbDecoderAdapter.swift`
- Modify: `ImageThat/Services/EncryptedResourceLoader.swift`, `ImageThat/Models/GoSource.swift`, `Tests/IntegrationTest.swift`

**Interfaces:**
- Consumes: `KeychainManager`, `PasswordStore`, `SourceBridge`.
- Produces: `SourceHostAdapter.make() -> SourceHost`. `GoSource.createPlayerItem(for:)` with a resource loader that fills content information from `SourceEntry.contentType` and reads through `SourceReadAt`.

- [ ] **Step 1: Write failing tests**

- A password saved through `PasswordStore` under a vault's existing key is returned by the `secretGet` callback under the key from `VaultKey`.
- `ThumbDecoderAdapter` returns JPEG bytes for a fixture image and a fixture video.
- `createPlayerItem` for a fixture video becomes `.readyToPlay`, and the same for a fixture vault video.

- [ ] **Step 2: Run to verify they fail**

Run: `make test-logic`
Expected: FAIL

- [ ] **Step 3: Implement the adapters**

`secretGet` calls `PasswordStore`'s existing load path for vault keys, so Touch ID behaviour is unchanged, and uses Keychain items under the service's existing naming for `source/...` and `googleDrive/...` keys. `EncryptedResourceLoader`'s content-type lookup takes the type from the caller when one is supplied, and the old extension lookup stays until Task 13 removes its callers. No decrypted bytes are written to a file by any adapter.

- [ ] **Step 4: Run to verify they pass**

Run: `make test-logic`
Expected: PASS

- [ ] **Step 5: Commit**

### Task 11: Add Source UI and sidebar

**Files:**
- Create: `ImageThat/Views/AddSourceSheet.swift`, `ImageThat/Views/SourceSetupForm.swift`
- Modify: `ImageThat/Views/SidebarView.swift`, `ImageThat/App/ImageThatApp.swift`, `ImageThat/App/AppState.swift`, `ImageThat/Views/VaultUnlockSheet.swift`, `ImageThat/Views/BrowserView.swift`, `ImageThat/Resources/Info.plist`

**Interfaces:**
- Consumes: `SourceBridge.rows`, `SourceBridge.types`, `GoSource`.
- Produces: `AppState.showAddSource: Bool`, `AppState.addSource(typeID:values:)`, `AppState.open(row:)`, `AppState.removeSource(row:)`. `SidebarItem` gains `sourceID: String?` and is built from `SourceRow`.

- [ ] **Step 1: Write failing tests**

Add logic checks: rows group into sections in `TypeInfo.Order`, an empty section produces no group, `SourceSetupForm` validation blocks an empty required field.

- [ ] **Step 2: Run to verify they fail**

Run: `make test-logic`
Expected: FAIL

- [ ] **Step 3: Build the sheet, the generic form and the sidebar**

`AddSourceSheet` lists `SourceTypeView`s, showing "Connected" when `canAdd` is false. `SourceSetupForm` draws one control per `Field.kind`. A single `folder` field opens `NSOpenPanel` without a form page. The Add Source button goes above the "Decrypted in memory only" label. Remove from Sidebar appears on root rows when `removable`. A source with `Actions` shows a button row at the top of the browser. ⌘O, ⇧⌘O and ⌘K open the matching setup directly. `restoreSession` initialises the bridge with `SourceHostAdapter.make()`, calls `Restore`, and opens `SourceLast`. Unlock prompts reuse `VaultUnlockSheet`. Add `NSLocalNetworkUsageDescription` to `Info.plist`.

- [ ] **Step 4: Run tests and build**

Run: `make test-logic && make build`
Expected: both pass.

- [ ] **Step 5: Commit**

### Task 12: Copies window on Go batches

**Files:**
- Modify: `ImageThat/Services/TransferCenter.swift`, the Copies window view, `ImageThat/App/AppState.swift`, `ImageThat/Models/MediaTransfer.swift`, `Tests/TransferCenterTest.swift`

**Interfaces:**
- Consumes: `SourceCopyStart`, `SourceBatches`, `SourceBatchCancel`, `SourceCancelAll`, `SourceRetryFailed`.
- Produces: `TransferCenter` as a view model only, publishing `BatchStatus` values. `AppState.copyFile` and drag-and-drop build `CopyItem`s.

- [ ] **Step 1: Rewrite `TransferCenterTest` for the view model**

Assert that a Go `BatchStatus` maps to the Copies window's rows, that retry-failed and cancel call through, and that `hasRunningCopies` follows `Finished`.

- [ ] **Step 2: Run to verify it fails**

Run: `make test-logic`
Expected: FAIL

- [ ] **Step 3: Replace the logic with calls to the bridge**

`copyFile` no longer branches on `EngineCopySource` or `TransferRetry`. The quit prompt uses `hasRunningCopies` and calls `SourceCancelAll`.

- [ ] **Step 4: Run to verify it passes**

Run: `make test-logic`
Expected: PASS

- [ ] **Step 5: Commit**

### Task 13: Remove the old Swift and unused exports

**Files:**
- Delete: `ImageThat/Models/FolderSource.swift`, `VaultSource.swift`, `DriveVaultSource.swift`, `GoogleDriveSource.swift`, `RemoteVaultSource.swift`, `ImageThat/Services/GoogleDriveService.swift`, `RemoteServerClient.swift`, `GocryptfsTransfer.swift`, `ImageThat/Views/AddServerSheet.swift`, `GoogleDriveSetupView.swift`
- Modify: `ImageThat/App/AppState.swift`, `ImageThat/Views/DetailView.swift`, `BrowserView.swift`, `SidebarView.swift`, `ImageThat/Services/GocryptfsBridge.swift`, `gocryptfs-lib/main.go`, `shared.go`, `copy.go`, `CLibGocryptfs/libgocryptfs.h`, `gocryptfs-lib/ctest/api_test.c`, `Tests/IntegrationTest.swift`, `Tests/RemoteServerTest.swift`, `Tests/SlowVideoTest.swift`

**Interfaces:**
- Consumes: Tasks 9 to 12.

- [ ] **Step 1: Delete the files and remove every reference**

Remove from `AppState` the source-specific state and functions, including `vaultBridges`, `serverClients`, Drive state, `RemoteLocation` and all `url.scheme` branches. Replace `mediaSource is VaultSource` checks in views with a `GoSource.isVault` property.

- [ ] **Step 2: Verify no references remain**

Run: `grep -rnE '\b(FolderSource|VaultSource|DriveVaultSource|GoogleDriveSource|RemoteVaultSource|GoogleDriveService|RemoteServerClient|GocryptfsTransfer|RemoteLocation)\b' ImageThat Tests`
Expected: no output.

- [ ] **Step 3: Move `SupportedFormats` to Go**

Delete `ImageThat/Utilities/SupportedFormats.swift` if nothing but `MediaItem(url:)` still uses it, and have `MediaItem` take its type from `SourceEntry`. Files opened from Finder go through a `folder` source for the parent directory.

- [ ] **Step 4: Remove exports nothing calls**

For each `//export Gocryptfs*`, delete it when a search of `ImageThat`, `Tests` and `gocryptfs-lib/ctest` finds no caller, and update the header and C test.

- [ ] **Step 5: Run everything**

Run: `make core-test && make golib-test && make web-test && make test-logic`
Expected: all pass.

- [ ] **Step 6: Commit**

### Task 14: Real-app verification

**Files:**
- Modify: `aj-log.md`, plus fixes for anything found.

**Interfaces:**
- Consumes: everything above.

- [ ] **Step 1: Build and launch**

Run: `make run`, after checking whether the user has ImageThat open. Do not quit their running app. If it is open, ask first.

- [ ] **Step 2: Check each item in the running app, using the Tests/fixtures data and a throwaway vault**

- Add a folder, a vault folder, Google Drive and a server through Add Source.
- Sections appear only when populated.
- Unlock with Touch ID and with a password saved before this change.
- Browse, thumbnails, a video playing from a folder and from a vault.
- Rename, delete, and an edited image save.
- Copy into a vault, then cancel one and retry one.
- Relaunch: all sources are listed, with at most one unlock.
- Unplug or rename a saved folder: the row dims and Remove works.
- ⌘O, ⇧⌘O and ⌘K work.

- [ ] **Step 3: Confirm Android and the web server still build**

Run: `make web-test && cd core && go test ./mobile/...`
Expected: PASS

- [ ] **Step 4: Record what was and wasn't checked in `aj-log.md`, and commit**

Anything needing the user's own Google account or Touch ID that could not be exercised is listed as not checked.
