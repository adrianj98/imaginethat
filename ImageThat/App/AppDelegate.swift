import AppKit

public class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set once the app's state exists, so quitting can see running copies.
    @MainActor public var transfers: TransferCenter?

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            NotificationCenter.default.post(name: Notification.Name("com.adrianm.imagethat.openExternalFile"), object: url)
        }
    }

    /// Frees the AI model first: its library aborts, leaving a crash report,
    /// if the process exits with a model still loaded.
    public func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AIEditQueue.shared.cancelAll() }
        AIEditor.shared.unloadNow()
    }

    /// Copies can't continue after a quit, so ask first, and let the ones
    /// being stopped clean up their temp files before the process goes.
    @MainActor public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if AIEditQueue.shared.jobs.contains(where: { $0.saves && $0.state.isActive }) {
            let alert = NSAlert()
            alert.messageText = "AI edits are still in the queue"
            alert.informativeText = "Quitting stops them, and the ones not finished are lost. Finished ones are already saved."
            alert.addButton(withTitle: "Keep Editing")
            alert.addButton(withTitle: "Quit Anyway")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        guard let transfers, transfers.hasRunningCopies else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Copies are still running"
        alert.informativeText = "Quitting stops them. Files already copied stay, and importing the same files again skips those."
        alert.addButton(withTitle: "Keep Copying")
        alert.addButton(withTitle: "Quit Anyway")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }

        transfers.cancelAll()
        Task { @MainActor in
            for _ in 0..<30 where transfers.hasRunningCopies {
                try? await Task.sleep(for: .milliseconds(100))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
