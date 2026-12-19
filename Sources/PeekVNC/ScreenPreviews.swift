import AppKit
import PeekCore
import SwiftUI

/// Screen previews for the connections page: captured from live sessions, written off the main
/// thread, and published so the detail pane refreshes when a new one lands.
@MainActor
final class ScreenPreviews: ObservableObject {
    static let shared = ScreenPreviews()

    /// Bumped whenever a preview is written or removed.
    @Published private(set) var revision = 0

    private let store = ScreenPreviewStore.standard()
    private let queue = DispatchQueue(label: "peekvnc.previews", qos: .utility)

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Preferences.screenPreviews) as? Bool ?? true
    }

    func capture(_ framebuffer: Framebuffer, for id: UUID) {
        guard Self.isEnabled else { return }
        let store = store
        queue.async {
            try? store.save(framebuffer, for: id)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Turned off while this was being written: don't leave it behind.
                    if !Self.isEnabled { store.delete(id) }
                    self.revision += 1
                }
            }
        }
    }

    func image(for id: UUID) -> NSImage? {
        guard Self.isEnabled, let data = try? Data(contentsOf: store.url(for: id)) else { return nil }
        return NSImage(data: data)
    }

    func delete(_ id: UUID) {
        let store = store
        queue.async { store.delete(id) }
        revision += 1
    }

    func deleteAll() {
        let store = store
        queue.async { store.deleteAll() }
        revision += 1
    }
}

extension EndpointTint {
    var color: Color {
        switch self {
        case .blue: .blue
        case .purple: .purple
        case .pink: .pink
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .teal: .teal
        case .graphite: .gray
        }
    }
}

extension Endpoint {
    /// The chosen symbol, or the default if this macOS doesn't have it.
    var resolvedSymbol: String {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil) == nil ? Endpoint.defaultSymbol : symbol
    }
}

/// Symbols offered in the connection editor (filtered to the ones this macOS has).
enum EndpointSymbols {
    static let all: [String] = [
        "display", "desktopcomputer", "laptopcomputer", "macmini", "macstudio", "macpro.gen3",
        "pc", "server.rack", "xserve", "cpu", "memorychip", "externaldrive.connected.to.line.below",
        "terminal", "tv", "play.tv", "gamecontroller", "printer", "camera",
        "house", "building.2", "briefcase", "cloud", "network", "globe",
        "lock.shield", "flask", "wrench.and.screwdriver", "music.note", "film", "cube",
        "leaf", "star",
    ].filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }
}
