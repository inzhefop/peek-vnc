import PeekCore
import SwiftUI

/// Root of a session window. The window's value is the endpoint id.
struct SessionWindow: View {
    let endpointID: UUID?
    @EnvironmentObject private var store: EndpointStore

    var body: some View {
        if let id = endpointID, let endpoint = store.endpoint(id) {
            SessionView(endpoint: endpoint, store: store)
                .id(id)
        } else {
            ContentUnavailableView("Connection Not Found", systemImage: "questionmark.square.dashed",
                                   description: Text("This saved connection no longer exists."))
                .frame(minWidth: 400, minHeight: 300)
        }
    }
}

struct SessionView: View {
    @StateObject private var controller: SessionController
    @Environment(\.dismiss) private var dismiss

    init(endpoint: Endpoint, store: EndpointStore) {
        _controller = StateObject(wrappedValue: SessionController(endpoint: endpoint, store: store))
    }

    var body: some View {
        ZStack {
            RemoteDesktopRepresentable(controller: controller, scaling: controller.scaling)
            overlay
        }
        .frame(minWidth: 320, minHeight: 200)
        .background(Color.black)
        .navigationTitle(controller.endpoint.displayName)
        .navigationSubtitle(controller.statusText)
        .toolbar { toolbar }
        .sheet(item: $controller.credentialRequest) { request in
            CredentialsSheet(endpoint: controller.endpoint, request: request,
                             onSubmit: controller.submitCredentials,
                             onCancel: { controller.credentialRequest = nil })
        }
        .onAppear { controller.connect() }
        .onDisappear { controller.disconnect() }
    }

    @ViewBuilder
    private var overlay: some View {
        switch controller.phase {
        case .connected:
            EmptyView()
        case .idle, .connecting, .authenticating:
            StatusCard {
                ProgressView().controlSize(.large)
                Text(controller.phase == .authenticating ? "Authenticating…" : "Connecting to \(controller.endpoint.address)…")
                    .font(.headline)
                Button("Cancel") { controller.disconnect() }
                    .keyboardShortcut(.cancelAction)
            }
        case .disconnected(let message):
            StatusCard {
                Image(systemName: message == nil ? "display" : "exclamationmark.triangle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(message == nil ? Color.secondary : Color.orange)
                Text(message == nil ? "Disconnected" : "Connection Failed").font(.headline)
                if let message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).frame(maxWidth: 360)
                }
                HStack {
                    Button("Close") { dismiss() }
                    Button("Reconnect") { controller.connect() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem {
            Picker("Scaling", selection: Binding(get: { controller.scaling }, set: { controller.setScaling($0) })) {
                Label("Fit to Window", systemImage: "arrow.down.right.and.arrow.up.left").tag(ScalingMode.fit)
                Label("Actual Size", systemImage: "1.square").tag(ScalingMode.actualSize)
            }
            .pickerStyle(.segmented)
            .help("Scale the remote screen to the window, or show it pixel-for-pixel")
        }
        ToolbarItem {
            Menu {
                Button("Send Ctrl-Alt-Delete") { controller.sendCtrlAltDel() }
                Button("Refresh Screen") { controller.refresh() }
                Button("Resize Window to Fit Screen") { controller.fitWindow() }
                Divider()
                if controller.phase == .connected {
                    Button("Disconnect") { controller.disconnect() }
                } else {
                    Button("Reconnect") { controller.connect() }
                }
            } label: {
                Label("Actions", systemImage: "ellipsis.circle")
            }
            .help("Session actions")
        }
    }
}

private struct StatusCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 14) { content }
            .padding(28)
            .frame(minWidth: 280)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(radius: 20)
    }
}

struct CredentialsSheet: View {
    let endpoint: Endpoint
    let request: CredentialRequest
    let onSubmit: (String, String, Bool) -> Void
    let onCancel: () -> Void

    @State private var username: String
    @State private var password = ""
    @State private var remember = true
    @FocusState private var focus: Field?

    private enum Field { case username, password }

    init(endpoint: Endpoint, request: CredentialRequest,
         onSubmit: @escaping (String, String, Bool) -> Void, onCancel: @escaping () -> Void) {
        self.endpoint = endpoint
        self.request = request
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _username = State(initialValue: endpoint.username)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield").font(.system(size: 30)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sign in to \(endpoint.displayName)").font(.headline)
                    Text(request.needsUsername ? "Enter the name and password of a user on that Mac."
                                               : "Enter the VNC password for \(endpoint.address).")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if let message = request.message {
                Label(message, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red).font(.callout)
            }
            Form {
                if request.needsUsername {
                    TextField("Username", text: $username)
                        .textContentType(.username)
                        .focused($focus, equals: .username)
                }
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                Toggle("Remember in Keychain", isOn: $remember)
            }
            .formStyle(.columns)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Connect") { onSubmit(username, password, remember) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(request.needsUsername && username.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { focus = request.needsUsername && username.isEmpty ? .username : .password }
    }
}
