# Add Source: one way to add every file source

Stage 1 of 3. Mac app only.

## Goal

Every file source is added the same way: click Add Source, choose a type, set it up. Each type is a self-contained module built into the app, so a new source such as an Insta360 X5 or a GoPro means adding one module.

| Stage | Delivers | Spec |
|---|---|---|
| 1. Add Source flow | One Add button, source modules, remembered folders and vaults | This document |
| 2. X5 as a file source | Browse and copy into a vault | Separate, after the restart test in `2026-11-09-insta360-wifi-research.md` |
| 3. X5 control panel | Photo, start and stop video, settings | Separate, after a capture test on the camera |

## What exists today

- `AppState` holds the logic for all sources. 44 places check a URL scheme or source type.
- `SidebarView` has fixed Favorites, Folders, Google Drive and Servers sections, with Connect rows even when unused.
- Open Folder and Open Vault replace the Folders section: three places assign `sidebarItems = [rootItem]`.
- Servers and Google Drive are remembered and restored at launch. For folders, only `lastOpenedFolderURL` is remembered.
- Setup screens: `NSOpenPanel` for folders and vaults, `GoogleDriveSetupView`, `AddServerSheet`.

## Rules this design keeps

- Working code is wrapped, not rewritten. Modules call today's `AppState` functions.
- Navigation, unlocking, Keychain + LAContext, and copying keep their current code paths.
- Decrypted vault content stays in memory. Saved entries hold paths only, never passwords.

## Source modules

A new file, `ImageThat/Models/SourceProvider.swift`, defines the protocol and the registry.

```swift
@MainActor
protocol SourceProvider {
    var id: String { get }               // stable, e.g. "server"
    var displayName: String { get }      // shown in the Add list
    var systemImage: String { get }
    var section: SidebarSection { get }
    func canAdd(_ appState: AppState) -> Bool
    func setup(_ appState: AppState, done: @escaping () -> Void) -> SourceSetup
    func restore(_ appState: AppState)
    func items(_ appState: AppState) -> [SidebarItem]
    func canRemove(_ item: SidebarItem, _ appState: AppState) -> Bool
    func remove(_ item: SidebarItem, _ appState: AppState)
}

enum SourceSetup {
    case picker(() -> Void)   // runs a system picker, no sheet page
    case form(AnyView)        // shown as the sheet's next page
}

enum SidebarSection: CaseIterable { case folders, googleDrive, servers }
```

`SidebarSection` sets the display order. Stage 2 adds `cameras`.

`SourceRegistry.all` is a single array listing the modules in Add-list order.

| Module | `section` | Setup | `canAdd` | `restore` | `remove` |
|---|---|---|---|---|---|
| `FolderProvider` | folders | Picker | Always | Builds rows from saved entries | Forgets the entry |
| `VaultProvider` | folders | Picker, reusing `openVault` | Always | Builds rows from saved entries, locked | Forgets the entry, releases the vault if open |
| `GoogleDriveProvider` | googleDrive | `GoogleDriveSetupView` | Only when not connected | Existing `restoreGoogleDriveSession` | Existing `disconnectGoogleDrive` |
| `ServerProvider` | servers | `AddServerSheet` | Always | Existing `restoreServers` | Existing `removeServer` |

`restoreGoogleDriveSession` and `restoreServers` change from private to internal so the modules can call them. Nothing else about them changes. The `setup` closures adapt how each screen closes: both sheets currently dismiss through `showGoogleDriveSetup` and `showAddServer`, and they gain a `done` callback that defaults to the current behaviour.

`canRemove` is true only for a source's root row. Child folders keep their current context menu.

Favorites are a shortcut to a path, not a source, so they stay outside the registry and unchanged.

## Add flow

A new `AddSourceSheet` shows `SourceRegistry.all` as a list with icon and name. A type whose `canAdd` is false shows "Connected" and cannot be chosen.

- `.picker` closes the sheet and runs the picker.
- `.form` moves to that type's setup screen inside the sheet, with a Back button.

An Add Source button at the bottom of `SidebarView` opens the sheet. It sits above the existing "Decrypted in memory only" label.

The menu commands and shortcuts stay: Open Folder ⌘O, Open Encrypted Vault ⇧⌘O, Connect Google Drive, Connect to Server ⌘K. They go straight to the matching setup without the list. Their labels do not change in this stage.

## Sidebar

Sections are built by looping over `SidebarSection.allCases` and collecting `items` from the modules in that section. A section with no items is not shown. The Connect Google Drive row, the Connect to Server row and the Servers header + button are removed.

The Google Drive "Connecting…" row stays and shows whenever a connection is in progress, so that section appears while connecting. The Google Drive header's × button stays.

A root row gets **Remove from Sidebar** in its context menu when `canRemove` is true.

## Remembering folders and vaults

A new setting, `addedLocalSources`, holds a JSON array of entries:

```json
[{ "path": "/Users/me/Photos", "kind": "folder" },
 { "path": "/Volumes/Backup/Private", "kind": "vault" }]
```

The kind is stored because a missing path cannot be inspected.

**Migration.** If `addedLocalSources` is absent at launch and `lastOpenedFolderURL` is set, the setting is created with that one entry, its kind taken from `isVault`. Only `file` URLs are seeded. A `gdrive://` last location does not create an entry.

**Adding.** The three `sidebarItems = [rootItem]` assignments become an insert-or-replace keyed on the root URL, so a new root joins the list and an existing one is refreshed in place and selected. New roots go at the end. Whichever code path opens a root with `rebuildSidebar: true` also saves the entry, so ⌘O, drag-open, Finder open and the Add flow all behave the same.

**Launch.** Every entry gets a row without being opened. `restoreSession` then opens the last location as it does today. A vault other than that one shows `lock.shield` and unlocks when clicked through the existing `tryUnlockVault`, so launch never triggers more than today's one unlock.

Opening a folder from a command-line argument still works. It adds an entry like any other open.

## Removing

Remove from Sidebar never touches files.

- **Folder:** the entry and row are forgotten.
- **Vault:** the entry and row are forgotten, and the bridge is removed from `vaultBridges` so its decrypted state is released. Saved passwords stay, so adding it back does not ask again.
- **Currently displayed source:** `mediaSource` is cleared and the empty state is shown. If the removed entry is the last-opened location, `lastOpenedFolderURL` is cleared so it does not return at next launch.
- **Google Drive and servers:** the existing disconnect and remove functions, unchanged.

## Errors

- Setup errors stay on each setup screen as they do today.
- Choosing a folder or vault that is already listed selects it and adds nothing.
- If a saved path is missing at launch, the row stays, dimmed. Clicking it shows "This folder isn't available right now", and Remove from Sidebar still works. The check runs at launch and on click only, so an offline disk is not polled.

## Testing

Logic tests, run with `make test-logic`:

- `SourceRegistry` lists the four modules with unique IDs.
- Migration seeds from a local `lastOpenedFolderURL`, skips `gdrive://`, and runs only when the setting is absent.
- Insert-or-replace adds a new root, and does not duplicate an existing one.
- Saved entries round-trip through JSON.
- Removing a vault removes its bridge, forgets its entry, and clears the last location when it matches.
- Removing never calls a file operation on the path.
- A missing path produces an unavailable row and keeps the entry.

Then `make build`, and a run of the real app to check:

- Each of the four types can be added through the sheet.
- Sections appear and disappear correctly.
- Two folders and a vault survive a relaunch, with only one unlock at launch.
- ⌘O and ⌘K still work.

## Done means

- Every source type in the registry is added through the one sheet.
- A new source type needs a new module file and one line in `SourceRegistry.all`, plus its `MediaSource`.
- Existing servers, Drive connection, favorites and last-opened folder are all still there after updating.
- All existing logic tests still pass.

## Out of scope

The X5, GoPro, camera controls, moving existing logic out of `AppState`, replacing the 44 existing scheme and type checks, Android and the web client.
