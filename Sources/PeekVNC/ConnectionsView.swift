import PeekCore
import SwiftUI

enum SidebarItem: Hashable {
    case endpoint(UUID)
    case nearby(UUID)
}

/// What the editor sheet is editing; `isNew` controls the title and save behaviour.
struct EditorTarget: Identifiable {
    var endpoint: Endpoint
    var isNew: Bool
    var id: UUID { endpoint.id }
}

/// The main window: saved connections plus Bonjour-discovered servers.
struct ConnectionsView: View {
    @EnvironmentObject private var store: EndpointStore
    @StateObject private var browser = BonjourBrowser()
    @Environment(\.openWindow) private var openWindow
    @State private var selection: SidebarItem?
    @State private var editing: EditorTarget?
    @State private var search = ""
    @State private var pendingDelete: Endpoint?

    private var filtered: [Endpoint] {
        guard !search.isEmpty else { return store.endpoints }
        return store.endpoints.filter {
            $0.displayName.localizedCaseInsensitiveContains(search) || $0.host.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            detail
        }
        .searchable(text: $search, placement: .sidebar, prompt: "Search")
        .toolbar {
            ToolbarItem {
                Button { newEndpoint() } label: { Label("New Connection", systemImage: "plus") }
                    .help("Add a VNC server")
            }
        }
        .modifier(SeamlessToolbar())
        .sheet(item: $editing) { target in
            EndpointEditor(target: target) { saved in
                store.save(saved)
                selection = .endpoint(saved.id)
            }
        }
        .confirmationDialog("Delete “\(pendingDelete?.displayName ?? "")”?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { endpoint in
            Button("Delete", role: .destructive) { delete(endpoint) }
        } message: { _ in
            Text("Its saved password is removed from the Keychain too.")
        }
        .onReceive(NotificationCenter.default.publisher(for: .peekNewConnection)) { _ in newEndpoint() }
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
        .frame(minWidth: 640, minHeight: 400)
        .background(QuitWhenWindowCloses())
    }

    private var sidebar: some View {
        List(selection: $selection) {
            Section("Connections") {
                if filtered.isEmpty {
                    Text(search.isEmpty ? "No saved connections" : "No matches")
                        .foregroundStyle(.secondary)
                }
                ForEach(filtered) { endpoint in
                    SidebarRow(title: endpoint.displayName, subtitle: endpoint.address,
                               systemImage: endpoint.resolvedSymbol, tint: endpoint.tint.color)
                        .tag(SidebarItem.endpoint(endpoint.id))
                }
                .onMove { source, destination in
                    guard search.isEmpty else { return }
                    store.move(fromOffsets: source, toOffset: destination)
                }
            }
            if !browser.servers.isEmpty {
                Section("Nearby") {
                    ForEach(browser.servers) { server in
                        SidebarRow(title: server.name, subtitle: "Bonjour", systemImage: "dot.radiowaves.left.and.right", tint: .teal)
                            .tag(SidebarItem.nearby(server.id))
                    }
                }
            }
        }
        .contextMenu(forSelectionType: SidebarItem.self) { items in
            if let item = items.first, case .endpoint(let id) = item, let endpoint = store.endpoint(id) {
                Button("Connect") { connect(endpoint) }
                Button("Edit…") { editing = EditorTarget(endpoint: endpoint, isNew: false) }
                Button("Duplicate") { duplicate(endpoint) }
                Divider()
                Button("Delete…", role: .destructive) { pendingDelete = endpoint }
            }
        } primaryAction: { items in
            guard let item = items.first else { return }
            switch item {
            case .endpoint(let id): if let e = store.endpoint(id) { connect(e) }
            case .nearby(let id): if let s = browser.servers.first(where: { $0.id == id }) { Task { await addNearby(s, connect: true) } }
            }
        }
        .onDeleteCommand {
            if case .endpoint(let id) = selection { pendingDelete = store.endpoint(id) }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .endpoint(let id):
            if let endpoint = store.endpoint(id) {
                EndpointDetail(endpoint: endpoint,
                               onConnect: { connect(endpoint) },
                               onEdit: { editing = EditorTarget(endpoint: endpoint, isNew: false) })
            } else {
                placeholder
            }
        case .nearby(let id):
            if let server = browser.servers.first(where: { $0.id == id }) {
                NearbyDetail(server: server,
                             onAdd: { Task { await addNearby(server, connect: false) } },
                             onConnect: { Task { await addNearby(server, connect: true) } })
            } else {
                placeholder
            }
        case nil:
            placeholder
        }
    }

    private var placeholder: some View {
        ContentUnavailableView {
            Label("Peek VNC", systemImage: "display.2")
        } description: {
            Text(store.endpoints.isEmpty ? "Add a VNC server to get started." : "Select a connection.")
        } actions: {
            Button { newEndpoint() } label: { Label("New Connection", systemImage: "plus") }
                .prominentGlassButton()
                .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DetailBackground())
    }

    private func newEndpoint() {
        editing = EditorTarget(endpoint: Endpoint(), isNew: true)
    }

    private func connect(_ endpoint: Endpoint) {
        openWindow(id: SceneID.session, value: endpoint.id)
    }

    private func duplicate(_ endpoint: Endpoint) {
        var copy = endpoint
        copy.id = UUID()
        copy.name = "\(endpoint.displayName) Copy"
        copy.lastConnected = nil
        store.save(copy)
        let keychain = KeychainStore()
        if let pw = keychain.password(for: endpoint.id) {
            try? keychain.setPassword(pw, for: copy.id, label: "Peek VNC: \(copy.displayName)")
        }
        selection = .endpoint(copy.id)
    }

    private func delete(_ endpoint: Endpoint) {
        KeychainStore().deletePassword(for: endpoint.id)
        ScreenPreviews.shared.delete(endpoint.id)
        store.delete(endpoint.id)
        if selection == .endpoint(endpoint.id) { selection = nil }
    }

    private func addNearby(_ server: NearbyServer, connect: Bool) async {
        let resolved = await browser.resolve(server)
        let host = resolved?.host ?? "\(server.name).local"
        let port = resolved?.port ?? 5900
        if let existing = store.endpoints.first(where: { $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.port == port }) {
            selection = .endpoint(existing.id)
            if connect { self.connect(existing) }
            return
        }
        let endpoint = Endpoint(name: server.name, host: host, port: port)
        if connect {
            store.save(endpoint)
            selection = .endpoint(endpoint.id)
            self.connect(endpoint)
        } else {
            editing = EditorTarget(endpoint: endpoint, isNew: true)
        }
    }
}

/// On macOS 15+ the toolbar has no background of its own: one continuous bar over sidebar and
/// detail, with the glass controls floating on the content instead of a separate title strip.
private struct SeamlessToolbar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
        }
    }
}

private struct SidebarRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color

    var body: some View {
        HStack(spacing: 10) {
            SymbolTile(systemName: systemImage, size: 28, tint: tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 3)
    }
}

/// A faint accent wash behind the detail pane, so the glass above it has something to refract.
private struct DetailBackground: View {
    var tint: Color = .accentColor

    var body: some View {
        LinearGradient(colors: [tint.opacity(0.10), .clear], startPoint: .top, endPoint: .center)
            .ignoresSafeArea()
    }
}

/// Large icon (or the connection's last screen), title and subtitle at the top of a detail pane.
private struct DetailHero: View {
    let systemImage: String
    let title: String
    let subtitle: String
    var tint: Color = .accentColor
    var preview: NSImage?

    private static let previewBox = CGSize(width: 400, height: 225)

    var body: some View {
        VStack(spacing: 16) {
            if let preview {
                screenshot(preview)
            } else {
                SymbolTile(systemName: systemImage, size: 88, tint: tint)
                    .shadow(color: tint.opacity(0.35), radius: 18, y: 8)
            }
            VStack(spacing: 4) {
                Text(title)
                    .font(.largeTitle.weight(.semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    /// The screenshot with the connection's icon as a badge on its corner.
    private func screenshot(_ image: NSImage) -> some View {
        let box = Self.previewBox
        let scale = min(box.width / max(image.size.width, 1), box.height / max(image.size.height, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 22, y: 12)
            .overlay(alignment: .bottomLeading) {
                SymbolTile(systemName: systemImage, size: 40, tint: tint)
                    .shadow(color: .black.opacity(0.3), radius: 6, y: 3)
                    .offset(x: -12, y: 12)
            }
            .padding(.bottom, 4)
            .accessibilityLabel("Last screen of \(title)")
    }
}

private struct EndpointDetail: View {
    let endpoint: Endpoint
    let onConnect: () -> Void
    let onEdit: () -> Void

    @State private var hasPassword = false
    @State private var preview: NSImage?
    @ObservedObject private var previews = ScreenPreviews.shared
    @AppStorage(Preferences.screenPreviews) private var showPreviews = true

    private struct PreviewKey: Equatable {
        var id: UUID, revision: Int, enabled: Bool
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                DetailHero(systemImage: endpoint.resolvedSymbol, title: endpoint.displayName,
                           subtitle: endpoint.address, tint: endpoint.tint.color, preview: preview)

                HStack(spacing: 10) {
                    Button(action: onEdit) {
                        Label("Edit", systemImage: "slider.horizontal.3").frame(minWidth: 70)
                    }
                    .glassButton()
                    Button(action: onConnect) {
                        Label("Connect", systemImage: "play.fill").frame(minWidth: 110)
                    }
                    .prominentGlassButton()
                    .keyboardShortcut(.defaultAction)
                }
                .controlSize(.extraLarge)

                VStack(spacing: 0) {
                    InfoRow(icon: "person.fill", label: "Username",
                            value: endpoint.username.isEmpty ? "None" : endpoint.username)
                    Divider().padding(.leading, 44)
                    InfoRow(icon: "key.fill", label: "Password",
                            value: hasPassword ? "Saved in Keychain" : "Ask when connecting")
                    Divider().padding(.leading, 44)
                    InfoRow(icon: endpoint.viewOnly ? "eye.fill" : "cursorarrow.motionlines", label: "Mode",
                            value: endpoint.viewOnly ? "View only" : "Full control")
                    Divider().padding(.leading, 44)
                    InfoRow(icon: "photo.fill", label: "Picture", value: endpoint.quality.title)
                    Divider().padding(.leading, 44)
                    InfoRow(icon: endpoint.trustedServerKeys.isEmpty ? "shield" : "checkmark.shield.fill",
                            label: "Server identity",
                            value: endpoint.trustedServerKeys.isEmpty ? "Not verified" : "Verified",
                            valueTint: endpoint.trustedServerKeys.isEmpty ? nil : .green)
                    Divider().padding(.leading, 44)
                    InfoRow(icon: "clock.fill", label: "Last connected",
                            value: endpoint.lastConnected.map { $0.formatted(.relative(presentation: .named)) } ?? "Never")
                }
                .padding(.vertical, 6)
                .glassCard(cornerRadius: 18)
                .frame(maxWidth: 420)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 48)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DetailBackground(tint: endpoint.tint.color))
        .task(id: endpoint) { hasPassword = KeychainStore().hasPassword(for: endpoint.id) }
        .task(id: PreviewKey(id: endpoint.id, revision: previews.revision, enabled: showPreviews)) {
            preview = showPreviews ? previews.image(for: endpoint.id) : nil
        }
    }
}

private struct InfoRow: View {
    let icon: String
    let label: String
    let value: String
    var valueTint: Color?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            Text(label)
            Spacer(minLength: 16)
            Text(value)
                .foregroundStyle(valueTint ?? .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

private struct NearbyDetail: View {
    let server: NearbyServer
    let onAdd: () -> Void
    let onConnect: () -> Void

    var body: some View {
        VStack(spacing: 28) {
            DetailHero(systemImage: "dot.radiowaves.left.and.right", title: server.name,
                       subtitle: "Found on your local network", tint: .teal)
            HStack(spacing: 10) {
                Button(action: onAdd) { Label("Add…", systemImage: "plus").frame(minWidth: 70) }
                    .glassButton()
                Button(action: onConnect) { Label("Connect", systemImage: "play.fill").frame(minWidth: 110) }
                    .prominentGlassButton()
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.extraLarge)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DetailBackground(tint: .teal))
    }
}

extension Notification.Name {
    static let peekNewConnection = Notification.Name("PeekVNC.newConnection")
}
