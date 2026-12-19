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
                Section("Icon") {
                    IconPicker(symbol: $endpoint.symbol, tint: $endpoint.tint)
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

/// Symbol grid plus colour swatches, with a live preview tile.
private struct IconPicker: View {
    @Binding var symbol: String
    @Binding var tint: EndpointTint

    private let columns = Array(repeating: GridItem(.fixed(30), spacing: 6), count: 8)

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            SymbolTile(systemName: symbol, size: 52, tint: tint.color)
                .shadow(color: tint.color.opacity(0.3), radius: 8, y: 4)
                .animation(.snappy, value: tint)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    ForEach(EndpointTint.allCases) { option in
                        Button { tint = option } label: {
                            Circle()
                                .fill(option.color.gradient)
                                .frame(width: 18, height: 18)
                                .padding(3)
                                .overlay(Circle().strokeBorder(option == tint ? Color.primary.opacity(0.6) : .clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                        .help(option.rawValue.capitalized)
                        .accessibilityLabel(option.rawValue.capitalized)
                        .accessibilityAddTraits(option == tint ? .isSelected : [])
                    }
                }
                LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                    ForEach(EndpointSymbols.all, id: \.self) { name in
                        Button { symbol = name } label: {
                            Image(systemName: name)
                                .font(.system(size: 14))
                                .frame(width: 30, height: 30)
                                .foregroundStyle(name == symbol ? tint.color : .secondary)
                                .background(name == symbol ? tint.color.opacity(0.2) : .clear,
                                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(name)
                        .accessibilityAddTraits(name == symbol ? .isSelected : [])
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}
