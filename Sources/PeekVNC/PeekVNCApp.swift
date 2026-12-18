import AppKit
import PeekCore
import SwiftUI

enum SceneID {
    static let main = "main"
    static let session = "session"
}

enum Preferences {
    static let commandKey = "commandKeyMapping"
    static let forwardShortcuts = "forwardShortcuts"
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Lets `swift run` (no .app bundle) behave like a normal foreground app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct PeekVNCApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = EndpointStore.standard()

    var body: some Scene {
        Window("Peek VNC", id: SceneID.main) {
            ConnectionsView()
                .environmentObject(store)
        }
        .defaultSize(width: 820, height: 520)
        .commands {
            CommandGroup(replacing: .newItem) {
                NewConnectionButton()
            }
        }

        WindowGroup("Session", id: SceneID.session, for: UUID.self) { $endpointID in
            SessionWindow(endpointID: endpointID)
                .environmentObject(store)
        }
        .defaultSize(width: 1280, height: 800)

        Settings {
            SettingsView()
        }
    }
}

private struct NewConnectionButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("New Connection…") {
            openWindow(id: SceneID.main)
            NotificationCenter.default.post(name: .peekNewConnection, object: nil)
        }
        .keyboardShortcut("n")
    }
}

struct SettingsView: View {
    @AppStorage(Preferences.commandKey) private var commandKey = CommandKeyMapping.superKey
    @AppStorage(Preferences.forwardShortcuts) private var forwardShortcuts = true

    var body: some View {
        Form {
            Picker("Send ⌘ Command as", selection: $commandKey) {
                ForEach(CommandKeyMapping.allCases) { Text($0.title).tag($0) }
            }
            Toggle("Send ⌘ shortcuts to the remote computer", isOn: $forwardShortcuts)
            Text("⌘Q, ⌘H, ⌘` and ⌃⌘F always stay with Peek VNC. ⌥-scroll pans the view in Actual Size mode.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize()
    }
}
