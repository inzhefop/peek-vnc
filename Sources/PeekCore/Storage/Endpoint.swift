import Foundation

public enum ScalingMode: String, Codable, CaseIterable, Sendable {
    case fit
    case actualSize
}

/// A saved VNC server. Passwords are never stored here; see `KeychainStore`.
public struct Endpoint: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    /// Only needed for macOS Screen Sharing (Apple Remote Desktop auth).
    public var username: String
    public var viewOnly: Bool
    public var scaling: ScalingMode
    public var lastConnected: Date?

    public init(id: UUID = UUID(), name: String = "", host: String = "", port: Int = 5900,
                username: String = "", viewOnly: Bool = false, scaling: ScalingMode = .fit,
                lastConnected: Date? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.viewOnly = viewOnly
        self.scaling = scaling
        self.lastConnected = lastConnected
    }

    public var displayName: String { name.isEmpty ? host : name }

    public var address: String {
        let h = host.contains(":") ? "[\(host)]" : host
        return port == 5900 ? h : "\(h):\(port)"
    }

    // Tolerate missing keys so older files keep loading as fields are added.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 5900
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        viewOnly = try c.decodeIfPresent(Bool.self, forKey: .viewOnly) ?? false
        scaling = try c.decodeIfPresent(ScalingMode.self, forKey: .scaling) ?? .fit
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
    }

    /// Splits user input like `host:5901` or `[::1]:5901`; `host:1` (below 100) is VNC display
    /// syntax for port 5901. A bare IPv6 address has no port. Returns nil port when there is none.
    public static func parseAddress(_ input: String) -> (host: String, port: Int?) {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            let host = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            if rest.hasPrefix(":"), let p = Int(rest.dropFirst()) { return (host, p) }
            return (host, nil)
        }
        let colons = s.filter { $0 == ":" }.count
        if colons == 1, let idx = s.firstIndex(of: ":"), let n = Int(s[s.index(after: idx)...]) {
            let port = n < 100 ? 5900 + n : n
            return (String(s[..<idx]), port)
        }
        return (s, nil)
    }
}
