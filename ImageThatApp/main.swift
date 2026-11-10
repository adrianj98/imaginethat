import SwiftUI
import AppKit
import ImageThatCore

@main
struct ImageThatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .task { appDelegate.transfers = appState.transfers }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Folder...") {
                    appState.openFolder()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Open Encrypted Vault...") {
                    appState.openVault()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Divider()

                Button("Connect Google Drive...") {
                    appState.beginSetup(typeID: "googleDrive")
                }

                Button("Connect to Server...") {
                    appState.beginSetup(typeID: "server")
                }
                .keyboardShortcut("k", modifiers: .command)
            }
        }

        Window("Copies", id: CopiesView.windowID) {
            CopiesView(transfers: appState.transfers)
        }
        .keyboardShortcut("j", modifiers: [.command, .shift])

        Settings {
            PreferencesView()
        }
    }
}
