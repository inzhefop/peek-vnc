import Foundation
import Security

public enum KeychainError: LocalizedError {
    case status(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .status(let s):
            let msg = SecCopyErrorMessageString(s, nil) as String? ?? "OSStatus \(s)"
            return "Keychain error: \(msg)"
        }
    }
}

/// Endpoint passwords as generic-password items in the login keychain,
/// keyed by endpoint UUID (so renaming or re-addressing an endpoint keeps its password).
public struct KeychainStore: Sendable {
    public let service: String

    public init(service: String = "com.peekvnc.PeekVNC.credentials") {
        self.service = service
    }

    private func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
    }

    public func password(for id: UUID) -> String? {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func hasPassword(for id: UUID) -> Bool {
        var q = query(id)
        q[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    /// `label` is what Keychain Access shows, e.g. "Peek VNC: myhost".
    public func setPassword(_ password: String, for id: UUID, label: String) throws {
        let data = Data(password.utf8)
        let update: [String: Any] = [kSecValueData as String: data, kSecAttrLabel as String: label]
        var status = SecItemUpdate(query(id) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(id)
            add.merge(update) { $1 }
            add[kSecAttrDescription as String] = "Peek VNC password"
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    public func deletePassword(for id: UUID) {
        SecItemDelete(query(id) as CFDictionary)
    }
}
