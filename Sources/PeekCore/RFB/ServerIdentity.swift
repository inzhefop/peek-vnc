import CryptoKit
import Foundation
import Security

/// A server's long-term key, for trust-on-first-use pinning (like TigerVNC's known hosts).
public struct ServerIdentity: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        /// RSA-AES server key.
        case rsa
        /// VeNCrypt X.509 certificate.
        case x509
    }

    public let kind: Kind
    /// Hex SHA-256 of the key message (RSA) or certificate DER (X.509). This is what is pinned.
    public let sha256: String
    /// Fingerprint as TigerVNC shows it, for comparing by eye.
    public let fingerprint: String
    /// Extra description: key size or certificate subject.
    public let details: String
    /// A *different* key of this kind was trusted before: possible man-in-the-middle.
    public let changed: Bool

    public var id: String { pin }
    /// Stored in `Endpoint.trustedServerKeys`.
    public var pin: String { "\(kind.rawValue):\(sha256)" }

    static func hex(_ bytes: some Sequence<UInt8>, separator: String = "") -> String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: separator)
    }

    static func rsa(keyMessage: [UInt8], bits: Int, trusted: [String]) -> ServerIdentity {
        // TigerVNC: first 8 bytes of SHA-1 over (u32 bit length ‖ modulus ‖ exponent).
        let short = Array(Insecure.SHA1.hash(data: keyMessage).prefix(8))
        return ServerIdentity(kind: .rsa, sha256: hex(SHA256.hash(data: keyMessage)),
                              fingerprint: hex(short, separator: "-"), details: "\(bits)-bit RSA key",
                              changed: trusted.contains { $0.hasPrefix(Kind.rsa.rawValue + ":") })
    }

    static func x509(certificate der: [UInt8], trusted: [String]) -> ServerIdentity {
        let summary = SecCertificateCreateWithData(nil, Data(der) as CFData)
            .flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? "Unknown subject"
        return ServerIdentity(kind: .x509, sha256: hex(SHA256.hash(data: der)),
                              fingerprint: hex(SHA256.hash(data: der), separator: ":").uppercased(),
                              details: "Certificate for “\(summary)”",
                              changed: trusted.contains { $0.hasPrefix(Kind.x509.rawValue + ":") })
    }
}
