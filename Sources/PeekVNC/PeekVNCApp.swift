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
    static let screenPreviews = "showScreenPreviews"
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Lets `swift run` (no .app bundle) behave like a normal foreground app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Quits the app when the window hosting this view is closed (used for the main window, so its
/// red close button ends the program, including any open sessions).
struct QuitWhenWindowCloses: NSViewRepresentable {
    final class Watcher: NSView {
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { _ in
                MainActor.assumeIsolated { NSApp.terminate(nil) }
            }
        }
    }

    func makeNSView(context: Context) -> Watcher { Watcher() }
    func updateNSView(_ nsView: Watcher, context: Context) {}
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
        .commands { SessionCommands() }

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
    @AppStorage(Preferences.screenPreviews) private var screenPreviews = true

    var body: some View {
        Form {
            Section {
                Toggle("Show screen previews", isOn: $screenPreviews)
                    .onChange(of: screenPreviews) { _, on in
                        if !on { ScreenPreviews.shared.deleteAll() }
                    }
            } header: {
                Text("Connections")
            } footer: {
                Text("Shows each connection's last screen instead of its icon. Previews are saved only on this Mac; turning this off deletes them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Picker("Send ⌘ Command as", selection: $commandKey) {
                    ForEach(CommandKeyMapping.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Send ⌘ shortcuts to the remote computer", isOn: $forwardShortcuts)
            } header: {
                Text("Keyboard")
            } footer: {
                Text("⌘Q, ⌘H, ⌘` and all ⌃⌘ shortcuts (Connection menu, full screen) stay with Peek VNC. ⌥-scroll pans the view in Actual Size mode.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize()
    }
}

/// Session actions live in the menu bar so session windows need no toolbar (slim title bar).
struct SessionCommands: Commands {
    @FocusedObject private var session: SessionController?

    var body: some Commands {
        CommandMenu("Connection") {
            Picker("Scaling", selection: Binding(
                get: { session?.scaling ?? .fit },
                set: { session?.setScaling($0) }
            )) {
                Text("Fit to Window").tag(ScalingMode.fit)
                    .keyboardShortcut("1", modifiers: [.command, .control])
                Text("Actual Size").tag(ScalingMode.actualSize)
                    .keyboardShortcut("2", modifiers: [.command, .control])
            }
            .pickerStyle(.inline)
            .disabled(session == nil)

            Picker("Picture Quality", selection: Binding(
                get: { session?.quality ?? .balanced },
                set: { session?.setQuality($0) }
            )) {
                ForEach(PictureQuality.allCases) { Text($0.title).tag($0) }
            }
            .disabled(session == nil)

            Button("Resize Window to Fit Screen") { session?.fitWindow() }
                .keyboardShortcut("0", modifiers: [.command, .control])
                .disabled(session?.phase != .connected)
            Divider()
            Button("Send Ctrl-Alt-Delete") { session?.sendCtrlAltDel() }
                .keyboardShortcut(.delete, modifiers: [.command, .control])
                .disabled(session?.phase != .connected)
            Button("Type Clipboard as Keystrokes") { session?.typeClipboard() }
                .keyboardShortcut("v", modifiers: [.command, .control])
                .disabled(session?.canTypeClipboard != true)
            Button("Refresh Screen") { session?.refresh() }
                .keyboardShortcut("r", modifiers: [.command, .control])
                .disabled(session?.phase != .connected)
            Divider()
            if session?.phase == .connected {
                Button("Disconnect") { session?.disconnect() }
                    .keyboardShortcut("d", modifiers: [.command, .control])
            } else {
                Button("Reconnect") { session?.connect() }
                    .keyboardShortcut("d", modifiers: [.command, .control])
                    .disabled(session == nil)
            }
        }
    }
}
