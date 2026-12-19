import Foundation

public enum ScalingMode: String, Codable, CaseIterable, Sendable {
    case fit
    case actualSize
}

/// Trade-off between picture fidelity and speed, expressed as the encodings the client asks for.
public enum PictureQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    /// ZRLE / lossless Tight: pixel-exact, heavier for the server and the network.
    case lossless
    /// Tight with high-quality JPEG for photo-like regions only; text and UI stay lossless.
    case balanced
    /// Tight with stronger JPEG and compression, for slow or remote connections.
    case lowBandwidth

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .lossless: return "Lossless"
        case .balanced: return "Balanced"
        case .lowBandwidth: return "Low Bandwidth"
        }
    }

    public var summary: String {
        switch self {
        case .lossless: return "Pixel-perfect. Best for local networks and fast servers."
        case .balanced: return "Sharp text with JPEG for photos and video. Smoothest on most networks."
        case .lowBandwidth: return "Stronger compression for slow or remote connections."
        }
    }
}

/// Colour of a connection's icon tile. The app maps these to system colours.
public enum EndpointTint: String, Codable, CaseIterable, Identifiable, Sendable {
    case blue, purple, pink, red, orange, yellow, green, teal, graphite
    public var id: String { rawValue }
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
    /// Accepted server keys (`ServerIdentity.pin`), for RSA-AES and VeNCrypt X.509.
    public var trustedServerKeys: [String]
    public var quality: PictureQuality
    /// SF Symbol name and colour for the connection's icon.
    public var symbol: String
    public var tint: EndpointTint

    public static let defaultSymbol = "display"

    public init(id: UUID = UUID(), name: String = "", host: String = "", port: Int = 5900,
                username: String = "", viewOnly: Bool = false, scaling: ScalingMode = .fit,
                lastConnected: Date? = nil, trustedServerKeys: [String] = [], quality: PictureQuality = .balanced,
                symbol: String = Endpoint.defaultSymbol, tint: EndpointTint = .blue) {
        self.quality = quality
        self.symbol = symbol
        self.tint = tint
        self.trustedServerKeys = trustedServerKeys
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
        trustedServerKeys = try c.decodeIfPresent([String].self, forKey: .trustedServerKeys) ?? []
        quality = try c.decodeIfPresent(PictureQuality.self, forKey: .quality) ?? .balanced
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? Endpoint.defaultSymbol
        tint = (try? c.decodeIfPresent(EndpointTint.self, forKey: .tint)) ?? .blue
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
