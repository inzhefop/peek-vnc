import CommonCrypto
import CryptoKit
import Foundation
import Security

/// AES in EAX mode (Bellare–Rogaway–Wagner), as used by the RSA-AES security types.
/// Built from AES-ECB (CTR keystream) and AES-CBC (CMAC) one-shot CommonCrypto calls.
final class AESEAX {
    private let key: [UInt8]
    private let k1: [UInt8]
    private let k2: [UInt8]

    init(key: [UInt8]) throws {
        precondition(key.count == 16 || key.count == 32)
        self.key = key
        let l = try Crypto.ecb(algorithm: CCAlgorithm(kCCAlgorithmAES), operation: CCOperation(kCCEncrypt),
                               key: key, data: [UInt8](repeating: 0, count: 16))
        k1 = Self.double(l)
        k2 = Self.double(k1)
    }

    private static func double(_ b: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var carry: UInt8 = 0
        for i in stride(from: 15, through: 0, by: -1) {
            out[i] = (b[i] << 1) | carry
            carry = b[i] >> 7
        }
        if carry != 0 { out[15] ^= 0x87 }
        return out
    }

    /// AES-CMAC (RFC 4493).
    func cmac(_ message: [UInt8]) throws -> [UInt8] {
        let blocks = max(1, (message.count + 15) / 16)
        var m = [UInt8](repeating: 0, count: blocks * 16)
        m.replaceSubrange(0..<message.count, with: message)
        let lastStart = (blocks - 1) * 16
        if message.count > 0 && message.count % 16 == 0 {
            for i in 0..<16 { m[lastStart + i] ^= k1[i] }
        } else {
            m[message.count] = 0x80
            for i in 0..<16 { m[lastStart + i] ^= k2[i] }
        }
        var out = [UInt8](repeating: 0, count: m.count + 16)
        let outCapacity = out.count
        var moved = 0
        let iv = [UInt8](repeating: 0, count: 16)
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, key, key.count, iv,
                             m, m.count, &out, outCapacity, &moved)
        guard status == CCCryptorStatus(kCCSuccess) else { throw AuthError.cryptoFailure(status) }
        return Array(out[(m.count - 16)..<m.count])
    }

    /// OMAC^t: CMAC over a 16-byte block holding `t`, followed by `data`.
    private func omac(_ t: UInt8, _ data: [UInt8]) throws -> [UInt8] {
        var m = [UInt8](repeating: 0, count: 16)
        m[15] = t
        return try cmac(m + data)
    }

    private func ctr(_ counter0: [UInt8], _ data: inout [UInt8]) throws {
        guard !data.isEmpty else { return }
        let blocks = (data.count + 15) / 16
        var counters = [UInt8](repeating: 0, count: blocks * 16)
        var ctr = counter0
        for b in 0..<blocks {
            counters.replaceSubrange(b * 16..<(b + 1) * 16, with: ctr)
            for i in stride(from: 15, through: 0, by: -1) { // 128-bit big-endian increment
                ctr[i] &+= 1
                if ctr[i] != 0 { break }
            }
        }
        let stream = try Crypto.ecb(algorithm: CCAlgorithm(kCCAlgorithmAES), operation: CCOperation(kCCEncrypt),
                                    key: key, data: counters)
        for i in 0..<data.count { data[i] ^= stream[i] }
    }

    func seal(nonce: [UInt8], header: [UInt8], plaintext: [UInt8]) throws -> (ciphertext: [UInt8], tag: [UInt8]) {
        let n = try omac(0, nonce)
        let h = try omac(1, header)
        var c = plaintext
        try ctr(n, &c)
        let cTag = try omac(2, c)
        return (c, (0..<16).map { n[$0] ^ h[$0] ^ cTag[$0] })
    }

    func open(nonce: [UInt8], header: [UInt8], ciphertext: [UInt8], tag: [UInt8]) throws -> [UInt8] {
        let n = try omac(0, nonce)
        let h = try omac(1, header)
        let cTag = try omac(2, ciphertext)
        var diff: UInt8 = 0
        for i in 0..<16 { diff |= tag[i] ^ n[i] ^ h[i] ^ cTag[i] }
        guard diff == 0 else { throw VNCError.protocolError("Encrypted message failed authentication") }
        var p = ciphertext
        try ctr(n, &p)
        return p
    }
}

/// One direction of the RSA-AES encrypted channel: messages are
/// `u16 length (also the EAX header) ‖ ciphertext ‖ 16-byte tag`, with a 16-byte
/// little-endian counter nonce starting at zero.
final class EAXChannel {
    static let maxMessage = 8192
    private let eax: AESEAX
    private var nonce = [UInt8](repeating: 0, count: 16)

    init(key: [UInt8]) throws {
        eax = try AESEAX(key: key)
    }

    private func nextNonce() -> [UInt8] {
        let current = nonce
        for i in 0..<16 {
            nonce[i] &+= 1
            if nonce[i] != 0 { break }
        }
        return current
    }

    func frame(_ plaintext: [UInt8]) throws -> [UInt8] {
        let header = be16(UInt16(plaintext.count))
        let (c, tag) = try eax.seal(nonce: nextNonce(), header: header, plaintext: plaintext)
        return header + c + tag
    }

    func unframe(header: [UInt8], ciphertext: [UInt8], tag: [UInt8]) throws -> [UInt8] {
        try eax.open(nonce: nextNonce(), header: header, ciphertext: ciphertext, tag: tag)
    }
}

/// RSA-AES security types (RA2 = 5, RA2ne = 6, RA2_256 = 129, RA2ne_256 = 130), as implemented
/// by TigerVNC and spoken by wayvnc (Raspberry Pi OS) and RealVNC Server.
enum RSAAESAuth {
    static func isAllEncrypted(_ type: UInt8) -> Bool { type == 5 || type == 129 }
    static func keyBits(_ type: UInt8) -> Int { type == 129 || type == 130 ? 256 : 128 }

    /// Runs the exchange up to and including sending credentials. Leaves the stream encrypted
    /// for the rest of the session for RA2/RA2_256, unencrypted for the "ne" variants.
    /// `verifyServerKey` gets the server key message and bit length; it throws to abort before
    /// anything secret is sent.
    static func authenticate(_ s: SocketStream, type: UInt8, username: String?, password: String,
                             verifyServerKey: ([UInt8], Int) throws -> Void = { _, _ in }) throws {
        let keyBits = keyBits(type)
        let randomSize = keyBits / 8

        // 1. Server public key: u32 bit length, modulus, exponent (each ceil(bits/8) bytes).
        let serverBits = Int(try s.u32())
        guard (1024...8192).contains(serverBits) else { throw VNCError.protocolError("Bad server RSA key size \(serverBits)") }
        let serverLen = (serverBits + 7) / 8
        let serverN = try s.bytes(serverLen)
        let serverE = try s.bytes(serverLen)
        let serverKeyMessage = be32(UInt32(serverBits)) + serverN + serverE
        try verifyServerKey(serverKeyMessage, serverBits)
        let serverKey = try RSAKeys.publicKey(modulus: serverN, exponent: serverE, bits: serverBits)

        // 2. Our public key, then our random encrypted to the server.
        let client = try RSAKeys.generate(bits: 2048)
        let clientKeyMessage = be32(2048) + client.modulus + client.exponent
        try s.write(clientKeyMessage)
        let clientRandom = try Crypto.randomBytes(randomSize)
        let encryptedClientRandom = try RSAKeys.encrypt(clientRandom, with: serverKey)
        try s.write(be16(UInt16(encryptedClientRandom.count)) + encryptedClientRandom)

        // 3. Server random, encrypted to us.
        let encryptedLength = Int(try s.u16())
        guard encryptedLength == client.modulus.count else { throw VNCError.protocolError("Bad RSA-AES random length") }
        let serverRandom = try RSAKeys.decrypt(try s.bytes(encryptedLength), with: client.privateKey)
        guard serverRandom.count == randomSize else { throw VNCError.protocolError("Bad RSA-AES random size") }

        // 4. Session keys: we send with H(serverRandom‖clientRandom), receive with H(clientRandom‖serverRandom).
        let sendKey = hash(keyBits, serverRandom + clientRandom).prefix(randomSize)
        let receiveKey = hash(keyBits, clientRandom + serverRandom).prefix(randomSize)
        try s.enableEncryption(send: EAXChannel(key: Array(sendKey)), receive: EAXChannel(key: Array(receiveKey)))

        // 5. Each side proves it saw the same two public keys.
        try s.write(hash(keyBits, clientKeyMessage + serverKeyMessage))
        let serverHash = try s.bytes(keyBits == 128 ? 20 : 32)
        guard serverHash == hash(keyBits, serverKeyMessage + clientKeyMessage) else {
            throw VNCError.protocolError("Server key verification failed (possible man-in-the-middle).")
        }

        // 6. Credentials: subtype 1 = username + password, 2 = password only.
        let subtype = try s.u8()
        var user: [UInt8] = []
        switch subtype {
        case 1:
            guard let username, !username.isEmpty else { throw VNCError.credentialsRequired(needsUsername: true) }
            user = Array(username.utf8.prefix(255))
        case 2:
            break
        default:
            throw VNCError.protocolError("Unknown RSA-AES credential subtype \(subtype)")
        }
        let pass = Array(password.utf8.prefix(255))
        try s.write([UInt8(user.count)] + user + [UInt8(pass.count)] + pass)

        if !isAllEncrypted(type) { s.disableEncryption() }
    }

    private static func hash(_ bits: Int, _ data: [UInt8]) -> [UInt8] {
        bits == 128 ? Array(Insecure.SHA1.hash(data: data)) : Array(SHA256.hash(data: data))
    }
}

enum RSAKeys {
    struct KeyPair {
        let privateKey: SecKey
        let modulus: [UInt8]   // padded to bits/8
        let exponent: [UInt8]  // padded to bits/8
    }

    static func generate(bits: Int) throws -> KeyPair {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: bits]
        var error: Unmanaged<CFError>?
        guard let priv = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let pub = SecKeyCopyPublicKey(priv),
              let der = SecKeyCopyExternalRepresentation(pub, &error) as Data? else {
            throw AuthError.cryptoFailure(-1)
        }
        // PKCS#1 RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }
        var reader = DERReader(bytes: Array(der))
        let seq = try reader.read(tag: 0x30)
        var inner = DERReader(bytes: seq)
        let n = try inner.read(tag: 0x02)
        let e = try inner.read(tag: 0x02)
        let len = bits / 8
        return KeyPair(privateKey: priv, modulus: leftPad(n, len), exponent: leftPad(e, len))
    }

    static func publicKey(modulus: [UInt8], exponent: [UInt8], bits: Int) throws -> SecKey {
        let body = derInteger(modulus) + derInteger(exponent)
        let der = [0x30] + derLength(body.count) + body
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: bits,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, &error) else {
            throw VNCError.protocolError("The server's RSA key is invalid.")
        }
        return key
    }

    static func encrypt(_ data: [UInt8], with key: SecKey) throws -> [UInt8] {
        var error: Unmanaged<CFError>?
        guard let out = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, Data(data) as CFData, &error) as Data? else {
            throw AuthError.cryptoFailure(-2)
        }
        return Array(out)
    }

    static func decrypt(_ data: [UInt8], with key: SecKey) throws -> [UInt8] {
        var error: Unmanaged<CFError>?
        guard let out = SecKeyCreateDecryptedData(key, .rsaEncryptionPKCS1, Data(data) as CFData, &error) as Data? else {
            throw VNCError.protocolError("Could not decrypt the server's key exchange.")
        }
        return Array(out)
    }

    static func leftPad(_ b: [UInt8], _ len: Int) -> [UInt8] {
        var v = Array(b.drop { $0 == 0 })
        if v.count < len { v = [UInt8](repeating: 0, count: len - v.count) + v }
        return v
    }

    static func derInteger(_ bytes: [UInt8]) -> [UInt8] {
        var b = Array(bytes.drop { $0 == 0 })
        if b.isEmpty { b = [0] }
        if b[0] & 0x80 != 0 { b.insert(0, at: 0) }
        return [0x02] + derLength(b.count) + b
    }

    static func derLength(_ n: Int) -> [UInt8] {
        if n < 0x80 { return [UInt8(n)] }
        if n < 0x100 { return [0x81, UInt8(n)] }
        return [0x82, UInt8(n >> 8), UInt8(n & 0xFF)]
    }

    struct DERReader {
        let bytes: [UInt8]
        var pos = 0

        mutating func read(tag: UInt8) throws -> [UInt8] {
            guard pos + 2 <= bytes.count, bytes[pos] == tag else { throw AuthError.cryptoFailure(-3) }
            pos += 1
            var length = Int(bytes[pos]); pos += 1
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count <= 3, pos + count <= bytes.count else { throw AuthError.cryptoFailure(-3) }
                length = 0
                for _ in 0..<count { length = length << 8 | Int(bytes[pos]); pos += 1 }
            }
            guard pos + length <= bytes.count else { throw AuthError.cryptoFailure(-3) }
            defer { pos += length }
            return Array(bytes[pos..<pos + length])
        }
    }
}
