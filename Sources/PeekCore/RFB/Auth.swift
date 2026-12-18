import CommonCrypto
import CryptoKit
import Foundation
import Security

enum AuthError: Error {
    case cryptoFailure(Int32)
    case badServerParameters
}

/// Classic VNC authentication (security type 2): DES-encrypt the server's 16-byte
/// challenge with the password as key, each key byte bit-reversed.
enum VNCAuth {
    static func response(challenge: [UInt8], password: String) throws -> [UInt8] {
        var key = [UInt8](repeating: 0, count: 8)
        let pw = Array((password.data(using: .isoLatin1, allowLossyConversion: true) ?? Data()).prefix(8))
        for (i, b) in pw.enumerated() { key[i] = reverseBits(b) }
        return try Crypto.ecb(algorithm: CCAlgorithm(kCCAlgorithmDES), operation: CCOperation(kCCEncrypt), key: key, data: challenge)
    }

    static func reverseBits(_ b: UInt8) -> UInt8 {
        var v = b, r: UInt8 = 0
        for _ in 0..<8 { r = (r << 1) | (v & 1); v >>= 1 }
        return r
    }
}

/// Apple Remote Desktop authentication (security type 30), as used by macOS Screen Sharing.
/// Diffie-Hellman key agreement; MD5(shared secret) is the AES-128 key used to encrypt a
/// 128-byte block holding the NUL-terminated username (bytes 0..<64) and password (64..<128).
enum ARDAuth {
    static func response(
        generator: UInt16, prime: [UInt8], serverPublicKey: [UInt8],
        username: String, password: String
    ) throws -> [UInt8] {
        let keyLength = prime.count
        guard keyLength > 0, serverPublicKey.count == keyLength else { throw AuthError.badServerParameters }
        let p = BigUInt(bigEndian: prime)
        let privateKey = BigUInt(bigEndian: try Crypto.randomBytes(keyLength))
        let publicKey: BigUInt
        let shared: BigUInt
        do {
            publicKey = try BigUInt.modPow(BigUInt(UInt64(generator)), privateKey, p)
            shared = try BigUInt.modPow(BigUInt(bigEndian: serverPublicKey), privateKey, p)
        } catch {
            throw AuthError.badServerParameters
        }
        let aesKey = Array(Insecure.MD5.hash(data: shared.bigEndianBytes(count: keyLength)))

        var credentials = try Crypto.randomBytes(128)
        put(username, into: &credentials, at: 0)
        put(password, into: &credentials, at: 64)
        let encrypted = try Crypto.ecb(algorithm: CCAlgorithm(kCCAlgorithmAES), operation: CCOperation(kCCEncrypt), key: aesKey, data: credentials)
        return encrypted + publicKey.bigEndianBytes(count: keyLength)
    }

    private static func put(_ s: String, into block: inout [UInt8], at offset: Int) {
        let bytes = Array(s.utf8.prefix(63))
        for (i, b) in bytes.enumerated() { block[offset + i] = b }
        block[offset + bytes.count] = 0
    }
}

enum Crypto {
    static func ecb(algorithm: CCAlgorithm, operation: CCOperation, key: [UInt8], data: [UInt8]) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count + 16)
        let outCapacity = out.count
        var moved = 0
        let status = CCCrypt(operation, algorithm, CCOptions(kCCOptionECBMode),
                             key, key.count, nil, data, data.count, &out, outCapacity, &moved)
        guard status == CCCryptorStatus(kCCSuccess) else { throw AuthError.cryptoFailure(status) }
        return Array(out.prefix(moved))
    }

    static func randomBytes(_ n: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: n)
        let status = SecRandomCopyBytes(kSecRandomDefault, n, &bytes)
        guard status == errSecSuccess else { throw AuthError.cryptoFailure(status) }
        return bytes
    }
}
