import AppKit
import SwiftUI
import ImageThatCore

/// Drives copy in the real DetailView: the Copy and Select buttons (clicked
/// where they are drawn; SwiftUI builds no accessibility tree here), a dragged selection, Esc, and Edit > Copy. Uses
/// the real clipboard, so it saves what was there and puts it back. Not part
/// of `make test-logic`: it opens a window and takes focus.
///
///     IntegrationTest copy-ui <folder with one image then one video> <output folder>
/// Drives copy in the real DetailView: S for select mode, Esc, and
/// Edit > Copy (⌘C), checking what lands on the clipboard. Uses the real clipboard, so it saves what was there and puts it
/// back. Not part of `make test-logic`: it opens a window and takes focus.
///
/// Not driven here, needs a person: the toolbar's Select and Copy buttons
/// (synthetic clicks press no SwiftUI button in this window, not even the
/// existing Info toggle, and there's no accessibility tree to press them by)
/// and dragging out a selection (synthetic drags don't reach the overlay).
/// Cutting the selection is covered by CopyTest.
///
///     IntegrationTest copy-ui <folder with one image then one video> <output folder>
@MainActor
enum CopyUITest {
    static func run(folder: String, output: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            let ok = await script(folder: folder, output: output)
            exit(ok ? 0 : 1)
        }
        app.run()
    }

    static func pastedSize() -> [Int] {
        guard let data = NSPasteboard.general.data(forType: .png),
              let rep = NSBitmapImageRep(data: data) else { return [] }
        return [rep.pixelsWide, rep.pixelsHigh]
    }

    /// A real ⌘C key press: the Edit menu takes it as its key equivalent,
    /// as in the app.
    static func copy() async -> [Int] {
        NSPasteboard.general.clearContents()
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .command,
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: ViewerUITest.window.windowNumber, context: nil,
                                         characters: "c", charactersIgnoringModifiers: "c",
                                         isARepeat: false, keyCode: 8)!
            NSApp.postEvent(event, atStart: false)
        }
        await ViewerUITest.pause(0.5)
        return pastedSize()
    }

    static func script(folder: String, output: String) async -> Bool {
        var failures = 0
        func say(_ s: String) { print(s); fflush(stdout) }
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            if !ok { failures += 1 }
            say("  \(ok ? "PASS" : "FAIL"): \(name)  [\(detail)]")
        }

        // Keep the user's clipboard.
        let saved = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        }
        defer {
            NSPasteboard.general.clearContents()
            let items = saved.map { pairs -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (t, d) in pairs { item.setData(d, forType: t) }
                return item
            }
            NSPasteboard.general.writeObjects(items)
        }

        ViewerUITest.out = URL(fileURLWithPath: output)
        try? FileManager.default.createDirectory(at: ViewerUITest.out, withIntermediateDirectories: true)

        let app = NSApplication.shared
        // Edit > Copy, as the app has, so ⌘C reaches .onCopyCommand.
        let mainMenu = NSMenu()
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editItem.submenu = edit
        mainMenu.addItem(editItem)
        app.mainMenu = mainMenu

        let appState = AppState()
        appState.openDirectory(url: URL(fileURLWithPath: folder))
        for _ in 0..<50 where appState.mediaItems.count < 2 { await ViewerUITest.pause(0.1) }
        say("items: \(appState.mediaItems.map(\.name))")

        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1000, height: 700),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        ViewerUITest.window = window
        let hosting = NSHostingView(rootView: DetailView().environmentObject(appState))
        window.contentView = hosting
        ViewerUITest.host = hosting
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        appState.enterDetail(at: 0)
        await ViewerUITest.pause(1.5)
        for _ in 0..<20 where !window.isKeyWindow {
            NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            window.orderFrontRegardless()
            window.makeKey()
            await ViewerUITest.pause(0.3)
        }
        say("window key \(window.isKeyWindow)")

        // --- Image: 1200 x 800 ---
        var got = await copy()
        check("⌘C copies the whole image", got == [1200, 800], "\(got)")

        // S enters select mode; with nothing selected yet, ⌘C still copies
        // the whole image. Drawing the selection needs a real drag.
        await ViewerUITest.key("s", code: 1)
        ViewerUITest.shot("copy-01-select-mode")
        got = await copy()
        check("in select mode with no selection, ⌘C copies the whole image", got == [1200, 800], "\(got)")

        await ViewerUITest.key("\u{1b}", code: 53)
        check("Esc leaves select mode first, stays in the viewer", appState.viewMode == .detail, "\(appState.viewMode)")
        got = await copy()
        check("after Esc, ⌘C still works (viewer keeps focus)", got == [1200, 800], "\(got)")

        // --- Video: 320 x 180 ---
        appState.navigateNext()
        await ViewerUITest.pause(2.5)
        got = await copy()
        check("⌘C on a playing video copies the frame", got == [320, 180], "\(got)")

        await ViewerUITest.key("s", code: 1)
        got = await copy()
        check("select mode on a video still copies the frame", got == [320, 180], "\(got)")
        await ViewerUITest.key("\u{1b}", code: 53)
        await ViewerUITest.key("\u{1b}", code: 53)
        check("a second Esc goes back to the grid", appState.viewMode == .grid, "\(appState.viewMode)")

        window.close()
        say(failures == 0 ? "copy-ui: all passed" : "copy-ui: \(failures) failed")
        return failures == 0
    }
}
