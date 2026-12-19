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
        .overlay(alignment: .bottom) {
            if let toast = controller.toast {
                Label(toast.text, systemImage: toast.systemImage)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassCard(cornerRadius: 100)
                    .environment(\.colorScheme, .dark)
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .id(toast.id)
                    .allowsHitTesting(false)
            }
        }
        .animation(.spring(duration: 0.35), value: controller.toast)
        .frame(minWidth: 320, minHeight: 200)
        // Black only below the title bar: by default a background extends into the safe area, which
        // on macOS 26+ (content under the title bar) would paint the title bar black too.
        .background(Color.black, ignoresSafeAreaEdges: [])
        .navigationTitle(controller.endpoint.displayName)
        .focusedSceneObject(controller)
        .sheet(item: $controller.credentialRequest) { request in
            CredentialsSheet(endpoint: controller.endpoint, request: request,
                             onSubmit: controller.submitCredentials,
                             onCancel: { controller.credentialRequest = nil })
        }
        .sheet(item: $controller.identityRequest) { identity in
            ServerIdentitySheet(endpoint: controller.endpoint, identity: identity,
                                onTrust: { controller.trustServerIdentity(identity) },
                                onCancel: { controller.identityRequest = nil })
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
                    .glassButton()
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
                        .glassButton()
                    Button("Reconnect") { controller.connect() }
                        .prominentGlassButton()
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }
}

/// TigerVNC-style trust-on-first-use prompt for a server key.
struct ServerIdentitySheet: View {
    let endpoint: Endpoint
    let identity: ServerIdentity
    let onTrust: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: identity.changed ? "exclamationmark.shield.fill" : "checkmark.shield")
                    .font(.system(size: 34))
                    .foregroundStyle(identity.changed ? Color.red : Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text(identity.changed ? "The identity of “\(endpoint.displayName)” has changed"
                                          : "Verify the identity of “\(endpoint.displayName)”")
                        .font(.headline)
                    Text(identity.changed
                         ? "The server presented a different key than the one you trusted before. This can mean someone is intercepting the connection, or that the server was reinstalled or its key regenerated. Only continue if you know why it changed."
                         : "This is the first encrypted connection to \(endpoint.address). Check that the fingerprint below matches the server's before you continue. Your credentials are only sent after you trust it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(identity.details).font(.callout)
                LabeledContent("Fingerprint") {
                    Text(identity.fingerprint)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
                if identity.kind == .rsa {
                    Text("Same format as TigerVNC. SHA-256: \(identity.sha256)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                if identity.changed {
                    Button("Trust New Key and Connect", role: .destructive, action: onTrust)
                } else {
                    Button("Trust and Connect", action: onTrust)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

private struct StatusCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 14) { content }
            .controlSize(.large)
            .padding(28)
            .frame(minWidth: 280)
            .glassCard(cornerRadius: 24)
            .environment(\.colorScheme, .dark)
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
                    Text(request.needsUsername ? "Enter the name and password of a user account on that computer."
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
