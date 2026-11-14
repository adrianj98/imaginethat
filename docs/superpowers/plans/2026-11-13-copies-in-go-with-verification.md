# Every Copy in Go, Verified: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every copy, on every platform, runs in the Go engine. Each copy checks its result rsync-style with a read-back, and a re-run skips a file already there only when sampled contents match.

**Architecture:** A new package `core/transfer` owns the copy algorithm (retries, commit, landed-commit check, verification, re-run skip) over two small interfaces: a source (`xfer.Opener`, unchanged) and a `Dest`. Each backend supplies a `Dest` and a source: vault, plain local folder, plain Google Drive folder, server-decrypt server. The Mac sends every copy to Go as a job described by two JSON specs, and its Swift copy path is deleted.

**Tech Stack:** Go 1.26 (`core`, `gocryptfs-lib`, `webserver`), Swift (macOS app), cgo C API (`CLibGocryptfs/libgocryptfs.h`), gomobile (Android, `core/mobile`).

**Spec:** No separate spec: the user chose to go from the chat design straight to this plan (2026-11-13). The design decisions are listed below and are binding.

## Decisions made with the user

- After each copy: rsync-style check with read-back. Hash the source as it streams. After the commit, **re-read the source** and **decrypt or read back the destination**, hashing both. All three hashes must match. On a mismatch, delete the file this copy committed and copy once more. On a second mismatch, return an error and leave nothing.
- Re-run skip: a same-name file of the same size is compared by **samples** (64 KiB at the start, the end, and 6 evenly spaced). If they match, skip. Otherwise it is a conflict, and the existing file is untouched. A file of another size is a conflict.
- A retry that finds a file at the destination counts it as its own only if its full content hash equals this copy's stream hash. That closes the same-size impostor gap.
- **Everything in Go** (the user's words: "everything should be in go"). That covers plain folders, plain Google Drive and server-decrypt servers. The Mac's Swift copy path (`TransferRetry`, `checkDestination`, the `readChunks`/`writeChunks` branch of `copyFile`) is deleted once every case runs through Go. The project rule against replacing working systems is set aside here at the user's direct request.
- One plan, built in order, and the Mac keeps working after every task.

## Global Constraints

- Go only for copy logic. Swift keeps only UI and building job specs.
- Decrypted vault content is never written to disk, **except** where the user's chosen destination is a plain folder (an export, as today).
- Keychain + LAContext code is not touched. Passwords stay in memory, where `RemoteServerClient.passwords` already keeps them.
- Every go command uses `-tags without_openssl`.
- Error codes are added to `gocryptfs-lib/main.go`/`shared.go`, never renumbered. New: `rcMismatch = -11`, `rcConflict = -12`. `GocryptfsCopy` returns `1` for skipped.
- Each task ends with an `aj-log.md` entry and a commit ending `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Core changes are checked with `make core-test` **and** `make web-test`. `core/mobile` changes also need `make android-aar` and `make android-test`. `gocryptfs-lib` changes need `make golib-test`. Swift changes need `make build` and `make test-logic`.

## Review Focus

1. **Empty file (0 bytes):** copies, verifies and skips on a re-run like any other. Test: Task 2.
2. **A source edited between copy and verify:** after one resend it must report "source changed", not "content mismatch". Test: Task 2.
3. **Google Drive allows two files with the same name in a folder:** a copy must never create a second one, and must treat two existing ones as a conflict. Test: Task 4.
4. **The server-decrypt session expiring mid-copy** (the server locks idle sessions): the client unlocks again and carries on. Test: Task 5.
5. **Cancel during verification:** the committed file stays, because it is whole, and the copy reports cancelled; a re-run then skips it by samples. Test: Task 2.

---

## File Structure

| File | Responsibility |
|------|----------------|
| `core/xfer/xfer.go` (modify) | `Progress` gets a phase |
| `core/xfer/content.go` (new) | `Hash` and `SamplesEqual` over Openers |
| `core/transfer/transfer.go` (new) | `Dest`, `Copy`, `Result`, errors |
| `core/transfer/vault.go` (new) | `VaultDest` |
| `core/transfer/local.go` (new) | `LocalDest` (plain folder) |
| `core/transfer/drive.go` (new) | `DriveDest`, `DriveOpener` (plain Drive) |
| `core/transfer/server.go` (new) | `ServerDest`, `ServerOpener` (server-decrypt) |
| `core/remote/plain.go` (new) | server-decrypt client calls: unlock, upload, ranged read, list, delete |
| `core/vault/write.go`, `copy.go` (modify) | export `CreateContext`; `CopyIn` removed |
| `core/mobile/jobs.go` (modify) | uses `transfer.Copy`; `Job.Phase()`, `Job.Skipped()` |
| `gocryptfs-lib/copy.go` (modify) | `GocryptfsCopy`, `GocryptfsJobPhase`, `GocryptfsServerUnlock` |
| `CLibGocryptfs/libgocryptfs.h` (modify) | declarations |
| `ImageThat/Services/GocryptfsTransfer.swift` (modify) | `copy(source:dest:)` with specs |
| `ImageThat/App/AppState.swift`, `Services/TransferCenter.swift`, `Views/CopiesView.swift` (modify) | route every copy to Go; Verifying; delete the Swift path |
| `webserver/server/copy_faults_*_test.go` (modify, new) | fault table on `transfer.Copy`, new paths |

---

### Task 1: xfer: phase, hashing, samples

**Files:** Modify `core/xfer/xfer.go`. Create `core/xfer/content.go`, `core/xfer/content_test.go`.

**Interfaces (produces):**
```go
type Phase int32
const ( PhaseCopy Phase = iota; PhaseVerify )
func (p *Progress) SetPhase(ph Phase)
func (p *Progress) Phase() Phase           // Reset sets PhaseCopy

// Hash streams the source through a retrying Reader and returns its
// SHA-256 and size. opts.Progress, if set, counts the bytes.
func Hash(ctx context.Context, open Opener, opts Options) (sum [32]byte, size int64, err error)

// SamplesEqual compares 64 KiB samples of a and b: offset 0, size-64KiB,
// and 6 evenly spaced between. Sizes must be equal (else false, nil).
// Files up to 8*64 KiB are compared whole. Reads retry like a copy.
func SamplesEqual(ctx context.Context, a, b Opener, opts Options) (bool, error)
const SampleSize = 64 << 10
```

- [ ] Tests first, in `content_test.go`. `TestHashMatchesSHA256` (sizes 0, 1, 1 MiB + 7) checks against `sha256.Sum256`. `TestHashRetriesThroughBlips` uses a source failing every 3rd read. `TestSamplesEqual` covers: equal files → true; one byte changed at offset 0, at the end, and at each of the 6 sample offsets → false; a byte changed outside every sample → true (documents the limit); sizes differ → false; both empty → true. `TestPhase`: `SetPhase(PhaseVerify)` then `Phase()`; `Reset()` returns to `PhaseCopy`.
- [ ] Run: `cd core && go test -tags without_openssl ./xfer/`. Expected: compile failure.
- [ ] Implement. The sample offsets are `i*(size-SampleSize)/7` for i=0..7, deduplicated.
- [ ] Run with `-race`. Expected: ok. Then `make core-test`.
- [ ] Log, commit: "xfer: content hashes, sampled compare, and a verify phase".

---

### Task 2: core/transfer: the copy algorithm, on vaults

**Files:** Create `core/transfer/transfer.go`, `core/transfer/vault.go`, `core/transfer/transfer_test.go`. Modify `core/vault/write.go` (export `CreateContext`), `core/vault/copy.go` (delete `CopyIn` and `watchedReader`; keep `Opener`, `RawOpener`, cache functions), and `core/vault/copy_test.go` (move the `CopyIn` tests into `transfer_test.go`, adapted). Callers: `core/mobile/jobs.go`, `gocryptfs-lib/copy.go`, `webserver/server/copy_faults_*_test.go`.

**Interfaces (produces):**
```go
package transfer

// Dest is a place a copy can write one file.
type Dest interface {
	// Put writes r to a new file at path. Nothing is visible at path unless
	// every byte arrived. An existing file: an error matching fs.ErrExist.
	Put(ctx context.Context, path string, r io.Reader) (int64, error)
	// Open reads the file at path back.
	Open(path string) xfer.Opener
	// Size of the file at path; an error matching fs.ErrNotExist if none.
	Size(ctx context.Context, path string) (int64, error)
	Remove(ctx context.Context, path string) error
}

type Result struct {
	Size    int64
	Skipped bool // an identical file (by samples) was already there
}

var (
	ErrConflict = errors.New("transfer: a different file is already there")
	ErrMismatch = errors.New("transfer: the copy does not match the source")
)

func Copy(ctx context.Context, dst Dest, path string, src xfer.Opener, opts xfer.Options) (Result, error)

func VaultDest(s *vault.Session) Dest // Put → s.CreateContext; Open → s.Opener
```
`vault.Session.CreateContext(ctx, plainPath, r) (int64, error)` is today's unexported `create`.

**Algorithm of `Copy`**:
1. `Size(path)`. If a file exists with the same size, run `SamplesEqual` with the source: equal → `Result{Skipped: true}`; otherwise `ErrConflict`. Another size → `ErrConflict`. Nothing touched.
2. Copy as `vault.CopyIn` does today: a Reader with retries; `Put`; on a retryable write failure, `Restart`. The stream is hashed (a tee into SHA-256), and the hash is complete only if the Reader reached EOF in that attempt.
3. Landed commit: `Put` fails with fs.ErrExist after an earlier failed attempt, and that attempt's stream was complete. Count it as done only if `Hash(dst.Open(path)) == streamHash`. Otherwise `ErrConflict`, with the file left alone.
4. Verify: `opts.Progress.SetPhase(PhaseVerify)`, then in parallel `Hash(src)` and `Hash(dst.Open(path))`. The destination reader carries `opts.Progress`; the source reader carries none. Pass if all three hashes are equal. If the re-read source's size differs from the copied size: `Remove`, then `xfer.ErrSourceChanged`. On any other mismatch: `Remove`, then copy once more from step 2 (counted as one retry). A second mismatch: `Remove`, then `ErrMismatch`. `SetPhase(PhaseCopy)` on return.
5. Cancel during verify: return `context.Canceled` and **keep** the committed file.

- [ ] Tests first: the moved `CopyIn` tests (same assertions, through `Copy(ctx, VaultDest(s), …)`), plus:
  - `TestCopySkipsIdentical`, `TestCopyConflictSameSize`, `TestCopyConflictOtherSize`
  - `TestVerifyCatchesSourceMisreadAndResends`: one flipped byte on the first read only → recovers, 1 retry
  - `TestVerifyFailsTwiceLeavesNothing`: a flip on every first read of the region → `ErrMismatch`, nothing at path
  - `TestSourceEditedAfterCopy`: the size changes between copy and verify → `ErrSourceChanged`, nothing at path
  - `TestLandedCommitMustMatchContent`: the impostor case → `ErrConflict`, the impostor intact
  - `TestLandedCommitOwnCounts`: the rename lands and reports failure → success, one entry
  - `TestEmptyFile`: copy, verify, re-run skip
  - `TestCancelDuringVerifyKeepsFile`
  - `TestPhaseDuringVerify`: Progress reads `PhaseVerify` while verifying
- [ ] Run: `go test ./transfer/`. Expected: compile failure.
- [ ] Implement. Update callers: `core/mobile/jobs.go` `CopyFrom`/`CopyFile`, and `gocryptfs-lib/copy.go` `GocryptfsCopyFileIn`/`GocryptfsCopyVaultIn` (a skip returns 1). The fault table switches `s.CopyIn(…)` to `transfer.Copy(ctx, transfer.VaultDest(s), …)`.
- [ ] Turn on `TestCopyFaultsLaterSilentCorruption` and `TestCopyFaultsLaterSameSizeImpostor` (delete their `later` skips) and adapt them to `transfer.Copy`. Run them; expected: pass.
- [ ] `make core-test`, `make web-test`, `make golib-test`, `make android-aar`, `make android-test`: all pass. Copies now take about one more read each, so watch the fault table's time; a scenario past its deadline is a finding, not a reason to raise the deadline.
- [ ] Log, commit: "Copies verify their result and skip only identical files".

---

### Task 3: plain local folder destination

**Files:** Create `core/transfer/local.go`, `core/transfer/local_test.go`. Modify `webserver/server/copy_faults_test.go` (a new path, `local out`).

**Interfaces:** `func LocalDest(root string) Dest`. Path is relative to root, with `..` and absolute paths refused (`fs.ErrInvalid`). `Put` makes the missing parent directories and writes `.imagethat-upload-<random>` in the target directory. It fsyncs, then publishes without overwriting via `os.Link(temp, final)` followed by `os.Remove(temp)`, so an existing name gives `fs.ErrExist`. If `os.Link` returns `ENOTSUP`/`EPERM` (some network filesystems), it falls back to an `O_EXCL` check plus rename, and documents the small race. `Open` uses `xfer.OpenFile`. Stale temps older than 24 h are swept once per directory per `LocalDest`.

- [ ] Tests first: round trip; refuses existing; refuses `../x`; no temp left on a failed write (an unexported `createTemp` hook in package tests fails writes); `Copy` from a vault into `LocalDest` verifies; stale-temp sweep.
- [ ] Fault-table path `local out` (a vault file into a plain folder) with the source-side scenarios from `TestCopyFaultsFilesystem` (read errors, timeouts, outage past the window).
- [ ] Gates as in Task 2 (core, web). Log, commit: "Copies into plain folders run in Go".

---

### Task 4: plain Google Drive folder, as destination and source

**Files:** Create `core/transfer/drive.go`, `core/transfer/drive_test.go`, `webserver/server/copy_faults_plaindrive_test.go`.

**Interfaces:**
```go
// DriveDest writes plain files under the Drive folder rootID. A path's
// folders are found by name, and created by Put when missing.
func DriveDest(c *drive.Client, rootID string) Dest
// DriveOpener reads one plain Drive file by ID with ranged reads.
func DriveOpener(c *drive.Client, fileID string) xfer.Opener
```
`Put` does `Find` first: an existing name → `fs.ErrExist`. It uploads to a temp name with `NewUpload(ctx, …)`, then `Move` renames it to the final name, so a half-done upload is never visible under the final name. If `Find` returns two or more files with the name, that is `ErrConflict` (Drive allows duplicates; we never create one). `Size` uses `Find`. A path with folders: each component is resolved with `Find` on folders and cached in the `DriveDest`.

- [ ] Tests first, against `drivetest`: round trip; refuses existing; duplicate names → conflict; a cancelled upload leaves no file (cf. `TestCancelStopsADriveUpload`); `DriveOpener` reads equal bytes.
- [ ] Fault table: paths `plain drive up` and `plain drive down`, with the shared `wireFaults` and the 30 s Drive deadline.
- [ ] Gates: core, web. Log, commit: "Copies to and from plain Google Drive folders run in Go".

---

### Task 5: server-decrypt servers in Go

**Files:** Create `core/remote/plain.go`, `core/remote/plain_test.go`, `core/transfer/server.go`, `webserver/server/copy_faults_serverdecrypt_test.go`. The HTTP-level tests in `copy_faults_http_test.go` stay as they are.

**Interfaces:**
```go
// remote: a vault on a server-decrypt server, unlocked with its password.
func (c *Client) UnlockVault(ctx context.Context, vaultID, password string) (*PlainVault, error)
func (v *PlainVault) Upload(ctx context.Context, dir, name string, r io.Reader) (int64, error) // streamed POST /upload, with the stall watch
func (v *PlainVault) Opener(path string) xfer.Opener   // ranged GET /file
func (v *PlainVault) FileSize(ctx context.Context, path string) (int64, error) // GET /list of the parent
func (v *PlainVault) Remove(ctx context.Context, path string) error            // DELETE /entry
// transfer:
func ServerDest(v *remote.PlainVault) Dest
```
`PlainVault` keeps the password in memory and unlocks again once when a request answers 401 "vault is locked" (the server's idle lock), as `RemoteServerClient` does in Swift. The upload's stall watch is shared with `RawFS.CreateTempContext`: factor it out of `write.go` into an unexported helper used by both, with no behaviour change. The server's `handleUpload` refuses an existing file; check what status it sends (`writeVaultError`) and map it to `fs.ErrExist`.

- [ ] Tests first: `plain_test.go` against a real server-decrypt test server: unlock, wrong password, upload round trip, upload refuses existing, ranged read, re-unlock after the session is dropped (`srv` drops sessions; mirror `TestRawWritesLogInAgainAfterServerExpiry`).
- [ ] Fault table: paths `server-decrypt up` and `server-decrypt down` with `wireFaults`, cancel during stall, and a server restart.
- [ ] Gates: core, web. Log, commit: "Copies to and from server-decrypt servers run in Go".

---

### Task 6: one copy call in the Go library and Android

**Files:** Modify `gocryptfs-lib/copy.go`, `gocryptfs-lib/shared.go` (handle lookups), `CLibGocryptfs/libgocryptfs.h`, `gocryptfs-lib/ctest/*` (C test), `core/mobile/jobs.go`.

**Interfaces:**
```c
// Copies one file. src and dst are JSON specs. Returns 0 done, 1 skipped
// (identical file already there), or a negative code (rcConflict,
// rcMismatch, rcCancelled, ...).
int GocryptfsCopy(int jobID, const char *srcSpec, const char *dstSpec);
int GocryptfsJobPhase(int jobID);                 // 0 copy, 1 verify, -1 unknown job
int GocryptfsServerUnlock(int serverHandle, const char *vaultID, const char *password); // 0 or a code
```
Spec JSON, one object per side:

| kind | fields | source | dest |
|------|--------|--------|------|
| `file` | `path` (absolute) | `xfer.OpenFile` | — |
| `dir` | `root`, `path` | — | `LocalDest(root)` |
| `vault` | `session`, `path` | `Session.Opener` | `VaultDest` |
| `drive` | `handle`, `fileID` (src) or `rootID` + `path` (dst) | `DriveOpener` | `DriveDest` |
| `server` | `handle`, `vaultID`, `path` | `PlainVault.Opener` | `ServerDest` |

`server` needs a prior `GocryptfsServerUnlock` on that handle and vault; otherwise `rcLocked`. `GocryptfsCopyFileIn`/`GocryptfsCopyVaultIn` stay as thin wrappers, removed in Task 7 once the Mac has stopped calling them. Mobile: `Job.Phase() int`, `Job.Skipped() bool`.

- [ ] Shim tests first (`gocryptfs-lib`, `shimtest` tag): one copy per source/dest kind that the shim can reach without a network (file→vault, vault→dir, vault→vault, file→dir); skipped → 1; conflict → `rcConflict`; a bad spec → `rcInvalid` (use the existing invalid-argument code); phase reads 1 during verify.
- [ ] C test: `GocryptfsCopy` file→vault in `ctest`.
- [ ] Gates: `make core-test`, `make golib-test`, `make android-aar`, `make android-test`. Log, commit: "One copy call for every source and destination".

---

### Task 7: the Mac sends every copy to Go

**Files:** Modify `ImageThat/Services/GocryptfsTransfer.swift`, `ImageThat/App/AppState.swift` (`copyFile`, `engineCopy`, `EngineCopySource`, the import and drop paths), `ImageThat/Services/RemoteServerClient.swift` (also unlock through its Go handle), `ImageThat/Services/TransferCenter.swift`, `ImageThat/Views/CopiesView.swift`, `Tests/TransferCenterTest.swift`, `Tests/IntegrationTest.swift`, `Tests/RemoteServerTest.swift`.

**Interfaces:**
- Swift `enum CopyEndpoint` (`.file(URL)`, `.dir(root: URL, path: String)`, `.vault(GocryptfsBridge, String)`, `.drive(handle: Int32, fileID: String)`, `.driveFolder(handle: Int32, rootID: String, path: String)`, `.server(handle: Int32, vaultID: String, path: String)`) with `var specJSON: String`.
- `GocryptfsTransfer.copy(from: CopyEndpoint, to: CopyEndpoint, onProgress: (done, total, retries, verifying) -> Void) async throws -> Bool` (true = skipped).
- Each `MediaSource` gets `func copyEndpoint(for item: MediaItem) -> CopyEndpoint?`, and each `WritableMediaSource` gets `func copyEndpoint(forDestination path: String) -> CopyEndpoint?`, implemented per source. Server-decrypt: `RemoteServerClient`'s Go handle (`handle`), unlocked with `GocryptfsServerUnlock` when the Mac unlocks the vault; the password is already in `passwords`.
- `TransferCenter`: a file state `verifying`; the row reads "Verifying"; a skip comes from the `true` result; new failure texts for conflict ("A different file named X is already there", the existing wording) and mismatch ("The copy didn't match the original, even after copying it again").
- Deleted: `TransferRetry`, `checkDestination`, `SizeOnce`, `TransferSkip`, the Swift branch of `copyFile`, `EngineCopySource`. Also delete `writeChunks`/`existingFileSize` from `WritableMediaSource` and every source, **if** nothing else uses them; check with grep and keep any that are still used.

- [ ] Tests first (Mac logic tests): a copy into a plain folder verifies and lands; a re-run skips an identical file and reports a conflict for a same-size different file; a server-decrypt upload round trip (`RemoteServerTest` server-decrypt section); Copies window states include Verifying (`TransferCenterTest`). Adapt or remove tests of deleted types.
- [ ] `make build`, `make test-logic`: all pass.
- [ ] Remove `GocryptfsCopyFileIn`/`GocryptfsCopyVaultIn` if nothing calls them (`grep` Swift and Kotlin), and their header lines. `make golib-test`.
- [ ] Log, commit: "Mac: every copy runs in Go and is verified".

---

### Task 8: final check

- [ ] The fault table three times under `-race`; `make core-test`, `make web-test`, `make golib-test`, `make test-logic`, `make android-aar`, `make android-test`.
- [ ] No `later("piece 2…")` skips remain. Piece 3's skip remains.
- [ ] `aj-log.md` entry with what was and was not checked (Android UI and the Mac UI by hand; real Drive; a real server-decrypt server on another machine).
- [ ] Commit.
