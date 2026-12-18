import PeekCore
import SwiftUI

struct EndpointEditor: View {
    let isNew: Bool
    let onSave: (Endpoint) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var endpoint: Endpoint
    @State private var address: String
    @State private var password = ""
    @State private var hasSavedPassword: Bool
    @State private var forgetPassword = false
    @State private var error: String?

    private let keychain = KeychainStore()

    init(target: EditorTarget, onSave: @escaping (Endpoint) -> Void) {
        isNew = target.isNew
        self.onSave = onSave
        _endpoint = State(initialValue: target.endpoint)
        _address = State(initialValue: target.endpoint.host.isEmpty ? "" : target.endpoint.address)
        _hasSavedPassword = State(initialValue: KeychainStore().hasPassword(for: target.endpoint.id))
    }

    private var parsed: (host: String, port: Int) {
        let p = Endpoint.parseAddress(address)
        return (p.host, p.port ?? 5900)
    }

    private var isValid: Bool {
        !parsed.host.isEmpty && (1...65535).contains(parsed.port)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $endpoint.name, prompt: Text(parsed.host.isEmpty ? "My Server" : parsed.host))
                    TextField("Address", text: $address, prompt: Text("hostname, hostname:5901 or 10.0.0.2"))
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                }
                Section {
                    TextField("Username", text: $endpoint.username, prompt: Text("For Macs and Raspberry Pi (system login)"))
                        .textContentType(.username)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password,
                                prompt: Text(hasSavedPassword && !forgetPassword ? "Saved in Keychain" : "Ask when connecting"))
                        .textContentType(.password)
                    if hasSavedPassword && password.isEmpty {
                        Toggle("Forget saved password", isOn: $forgetPassword)
                    }
                } header: {
                    Text("Authentication")
                } footer: {
                    Text("Passwords are stored in your login Keychain.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Picker("Scaling", selection: $endpoint.scaling) {
                        Text("Fit to window").tag(ScalingMode.fit)
                        Text("Actual size").tag(ScalingMode.actualSize)
                    }
                    Picker("Picture quality", selection: $endpoint.quality) {
                        ForEach(PictureQuality.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("View only (don't send keyboard or mouse)", isOn: $endpoint.viewOnly)
                } footer: {
                    Text(endpoint.quality.summary).font(.caption).foregroundStyle(.secondary)
                }
                if !endpoint.trustedServerKeys.isEmpty {
                    Section {
                        LabeledContent("Server identity", value: "Verified")
                        Button("Forget Server Identity") { endpoint.trustedServerKeys = [] }
                    } footer: {
                        Text("After forgetting, you'll be asked to verify the server's fingerprint again on the next connection.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

            if let error {
                Text(error).foregroundStyle(.red).font(.callout).padding(.horizontal)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
            .padding()
        }
        .frame(width: 460)
        .navigationTitle(isNew ? "New Connection" : "Edit Connection")
    }

    private func save() {
        var e = endpoint
        e.host = parsed.host
        e.port = parsed.port
        e.name = e.name.trimmingCharacters(in: .whitespacesAndNewlines)
        e.username = e.username.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if !password.isEmpty {
                try keychain.setPassword(password, for: e.id, label: "Peek VNC: \(e.displayName)")
            } else if forgetPassword {
                keychain.deletePassword(for: e.id)
            }
        } catch {
            self.error = error.localizedDescription
            return
        }
        onSave(e)
        dismiss()
    }
}
