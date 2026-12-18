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
                    EndpointRow(endpoint: endpoint)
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
                        Label(server.name, systemImage: "dot.radiowaves.left.and.right")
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
            Button("New Connection…") { newEndpoint() }
        }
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

private struct EndpointRow: View {
    let endpoint: Endpoint

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "display")
                .foregroundStyle(.tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(endpoint.displayName).lineLimit(1)
                Text(endpoint.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct EndpointDetail: View {
    let endpoint: Endpoint
    let onConnect: () -> Void
    let onEdit: () -> Void

    @State private var hasPassword = false

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "display")
                .font(.system(size: 64, weight: .thin))
                .foregroundStyle(.tint)
            VStack(spacing: 6) {
                Text(endpoint.displayName).font(.largeTitle.weight(.semibold))
                Text(endpoint.address).font(.title3).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Button(action: onConnect) {
                Label("Connect", systemImage: "play.fill").frame(minWidth: 140)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Username", endpoint.username.isEmpty ? "—" : endpoint.username)
                row("Password", hasPassword ? "Saved in Keychain" : "Not saved")
                row("Mode", endpoint.viewOnly ? "View only" : "Full control")
                row("Picture", endpoint.quality.title)
                row("Server identity", endpoint.trustedServerKeys.isEmpty ? "Not verified" : "Verified")
                row("Last connected", endpoint.lastConnected.map { $0.formatted(.relative(presentation: .named)) } ?? "Never")
            }
            .font(.callout)
            Button("Edit…", action: onEdit)
            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: endpoint) { hasPassword = KeychainStore().hasPassword(for: endpoint.id) }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value)
        }
    }
}

private struct NearbyDetail: View {
    let server: NearbyServer
    let onAdd: () -> Void
    let onConnect: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 56, weight: .thin))
                .foregroundStyle(.tint)
            Text(server.name).font(.largeTitle.weight(.semibold))
            Text("Found on your local network").foregroundStyle(.secondary)
            HStack {
                Button("Add…", action: onAdd)
                Button(action: onConnect) { Label("Connect", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension Notification.Name {
    static let peekNewConnection = Notification.Name("PeekVNC.newConnection")
}
