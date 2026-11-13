# Drive backup: act when a remembered drive is plugged in

## Purpose

When a drive ImageThat knows is plugged in, the app notices and offers that
drive's backup, or starts it. A camera or card is copied into a default
destination such as a vault. A backup disk receives a copy of a vault or a
folder. The user sets this up once per drive and does not have to drag files
each time.

Success looks like this: plug in the Insta360 X5 with ImageThat open, and
either a prompt appears offering "Back up Insta360 X5 to Camera Vault", or the
copy starts by itself, depending on that drive's setting. Only files not backed
up before are copied.

## Decisions made with the user

| Question | Decision |
|---|---|
| Direction | Both, set per drive: import from the drive, or back up to the drive |
| Automation | Per drive: ask each time, or start automatically |
| App closed | Drives are noticed only while ImageThat is open, and at launch |
| Layout for an import | A dated folder per backup day |
| A file already backed up | Skipped, from a history kept per drive |
| A vault onto a backup disk | Its encrypted files as they are, with no unlock |

## Scope

Included:

- Remembering a drive and its settings.
- Noticing a remembered drive at launch and when it mounts.
- A prompt, or an automatic start, per drive.
- The two roles, import and backup disk.
- A backup history per drive, and an action to forget it.

Not included:

- Deleting anything from the drive after a backup.
- Noticing drives while ImageThat is closed.
- Prompting about a drive that has not been set up.
- Backing up a vault or folder that lives on Google Drive or a server. The
  origin of a backup-disk copy is a folder or vault on this Mac.
- Recognising a card after it is reformatted. It gets a new volume ID, so it is
  a new drive.
- A free-space check before the copy. A full destination fails the file it
  was writing, as copies do today.
- Cameras over Wi-Fi.

## How it behaves

### Remembering a drive

A remembered drive is a `folder` source with a drive record attached. The
sidebar row of a folder source on an external volume gains **Drive Backup…**,
which opens the settings sheet. Saving the sheet creates or updates the record.
**Remove from Sidebar** deletes the record and its history with the source.

The record holds:

- the volume ID macOS gives the drive, and the source's folder as a path
  relative to the volume's root;
- the role: `import` or `backupDisk`;
- the mode: `ask` or `auto`;
- for `import`, the destination: a source, an optional vault root on it, and a
  folder inside;
- for `backupDisk`, the origin: a folder source on this Mac and a path in it,
  which may be a vault's folder.

A volume with no ID cannot be remembered. The sheet says so and does not save.

### Recognising a drive

Swift reports every mounted volume at launch and every mount and unmount after
that, with the volume ID, the mount path and the name. Go matches the ID to a
record. If the mount path differs from the saved one, as when macOS mounts a
second `Insta360 X5` as `Insta360 X5 1`, Go updates the folder source's path, so
the row and the backup both follow the drive.

### When a remembered drive appears

Go plans the backup first, which is a walk of one folder tree.

- **Nothing to copy:** no prompt and no batch. The row's status line says
  "Backed up".
- **Mode `ask`:** a prompt appears in the main window: the drive's name, what
  will happen, the number of files and their total size, with **Back Up** and
  **Not Now**. Not Now dismisses it until the drive is next mounted.
- **Mode `auto`:** the batch starts and shows in the Copies window.

`auto` falls back to the prompt, with the reason shown, when the batch cannot
start unattended: the destination vault is locked and the saved password does
not open it, Touch ID is cancelled, or the destination or origin is offline.

One backup per drive runs at a time. A mount while that drive's batch is
running does nothing.

### Role: import

Every file under the source's folder is a candidate, except names starting with
a dot, which the folder source already hides. Non-media files are copied too;
this is a backup, not a browse.

A candidate is skipped when the drive's history holds it. The rest are copied
to:

```
<destination folder>/<drive name>/<YYYY-MM-DD>/<path under the source's folder>
```

The date is the day the backup starts by the Mac's clock. It is never taken
from the files: the X5's clock read 2018. File names and subfolders are kept,
because Insta360 Studio matches files by name and the trailer is read from the
end of the file.

Two backups on one day share a folder. A file changed on the card between them
has a new history key and is copied again; if its name is already in that day's
folder with another size, that file fails with the existing "already there with
a different size" error and the rest continue.

When the destination is a vault, the copy streams into it and is encrypted as
it is written, as every copy into a vault is today.

### Role: backup disk

The origin is mirrored onto the drive under the source's folder:

```
<source's folder on the drive>/<origin folder name>/<path under the origin>
```

When the origin is a vault's folder, its files are copied as stored, encrypted
names and `gocryptfs.conf` included. Nothing is unlocked and nothing is
decrypted, so the rule that decrypted vault content never reaches disk cannot
be broken by this path. The result opens as a vault with the same password.

A file is skipped when the history holds it **and** the drive has a file of
that name and size. A file whose origin changed is copied over the old copy.
A file missing from the drive is copied again, so a wiped disk refills.

The mirror only adds and replaces. A file deleted from the origin stays on the
drive.

### Backup history

Each drive has a history of what was copied. An entry is a hash of the file's
path under the folder, its size and its modification time, salted with a
random value made for that drive. **No file name is stored**, so the names of
files that now sit inside a vault are not readable from the history.

An entry is written when that file's copy finishes as done, or as skipped
because the destination already had it. A drive pulled mid-backup therefore
leaves the unfinished files out, and the next backup copies them.

The settings sheet has **Forget Backup History**, after which the next backup
copies everything again.

## Architecture

All plumbing is in Go, under `core/source`. Swift reports volumes and draws
the sheet and the prompt.

```
NSWorkspace mount/unmount ─▶ DriveWatcher (Swift) ─▶ SourceDriveAppeared/Gone
                                                            │
                         drives.go: match ID, fix path, plan│
                                                            ▼
              "drive" event ◀── prompt pending ── mode ask? ──▶ StartCopy (existing)
                    │                                               │
        DrivePromptView (Swift) ── SourceDriveStart ───────────────▶│
                                                                    ▼
                                             item finished ─▶ history entry
```

### Go

| Unit | What it does |
|---|---|
| `core/source/drives.go` | Drive records: load and save `drives.json` beside `sources.json`; `SetDrive`, `Drive`, `RemoveDrive`; `DriveAppeared`, `DriveGone`; pending prompts; start and dismiss |
| `core/source/driveplan.go` | Pure planning: given a record, a walker and a history, returns the `CopyItem`s, the count and the total size. No I/O of its own beyond the walker it is handed |
| `core/source/drivehistory.go` | The history: salted hashes in `drive-history/<source ID>.json`; `Has`, `Add`, `Forget` |
| `core/source/batch.go` | `CopyItem` gains `Replace`, which lets `copyOne` overwrite a destination of a different size instead of failing. A batch gains an optional per-item finish callback, which drive backups use to write history |
| `core/source/manager.go` | `setConfig` for a saved source, used to follow a changed mount path; `Remove` also removes the drive record and history |

The backup-disk walk reads the origin through its folder source for plain
folders. A vault's folder is read through the reserved `local` source by
absolute path, because the folder source marks a vault root and the app never
lists inside one; `local` is already the copy-only way to read files on this
Mac. Its walk is a plain directory walk in `driveplan.go`'s walker for local
paths.

`Event` gains kind `drive`, with the source ID, emitted when a prompt appears
or goes and when a drive's status line changes.

### Bridge exports (`gocryptfs-lib/source.go`)

- `SourceDriveAppeared(volumeID, mountPath, name)` and `SourceDriveGone(volumeID)`
- `SourceDriveGet(sourceID)` and `SourceDriveSet(sourceID, json)`
- `SourceDrivePrompts()`, `SourceDriveStart(sourceID)`, `SourceDriveDismiss(sourceID)`
- `SourceDriveForgetHistory(sourceID)`

### Swift

| Unit | What it does |
|---|---|
| `Services/DriveWatcher.swift` | Lists mounted volumes at launch and observes `NSWorkspace` mount and unmount; reads each volume's ID; calls the two exports. Also answers "which volume is this path on" for the settings sheet |
| `Views/DriveBackupSheet.swift` | The settings sheet: role, mode, destination or origin picker, Forget Backup History |
| `Views/DrivePromptView.swift` | The prompt, drawn from `SourceDrivePrompts` |
| `SourceBridge.swift`, `AppState.swift`, `SidebarView.swift` | Typed wrappers for the exports, the published prompt list, the row's menu item and status line |

## Errors

| Case | Behaviour |
|---|---|
| Drive pulled during a backup | The running file fails after the copy's normal retries and the rest fail in turn; the Copies window shows it; history holds only finished files; the next mount plans the remainder |
| Destination vault locked, `auto` | Try the saved password; if that fails, prompt with "Unlock Camera Vault to back up" |
| Destination or origin offline | `ask`: the prompt's button is disabled with the reason. `auto`: prompt with the reason |
| Destination or origin source was removed | The record is kept but marked unusable; the prompt says the backup needs setting up again and opens the sheet |
| Planning fails (drive unreadable) | No batch; the row's status line shows the error |
| `drives.json` or a history file is unreadable | The app starts; drive backup is off for the affected drive and the sheet shows why. Nothing is overwritten until the user saves |

## Testing

Go, with temporary folders standing in for drives:

- Planning: import paths under the dated folder; history skips; dot files left
  out; backup-disk paths mirror the origin; a changed origin file is planned
  with `Replace`; a file missing from the drive is planned again.
- History: no file name appears in the file; an entry is added only for a
  finished item; Forget empties it; two drives do not share entries.
- `DriveAppeared`: an unknown ID does nothing; a known ID with a new mount path
  updates the source; `ask` yields a prompt and no batch; `auto` yields a batch;
  `auto` with a locked vault and no saved password yields a prompt; nothing new
  yields neither.
- A backup interrupted by removing the source, then repeated, ends with every
  file at the destination exactly once.
- A vault backed up to a "disk" folder opens with the same password and lists
  the same files, and no plaintext is found in the disk folder.
- `Replace` on `copyOne`: overwrites a different size, still skips the same size.
- The shim test covers each new export.

Swift, in `Tests/IntegrationTest.swift`, with a fake volume list in place of
`NSWorkspace`: a remembered volume appearing produces a prompt; Back Up starts
a batch; Not Now clears it until the next mount; the sheet round-trips a record.

By hand, with the X5 on USB: set it up to import into a vault, replug, confirm
the prompt, the dated folder, and that a second plug-in copies nothing.
