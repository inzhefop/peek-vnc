import CommonCrypto
import CryptoKit
@testable import PeekCore
import XCTest

final class AuthTests: XCTestCase {
    func testReverseBits() {
        XCTAssertEqual(VNCAuth.reverseBits(0b0000_0001), 0b1000_0000)
        XCTAssertEqual(VNCAuth.reverseBits(0b1100_1010), 0b0101_0011)
    }

    func testVNCAuthMatchesOpenSSLVector() throws {
        // openssl enc -des-ecb -K <bit-reversed "secret"> -nopad over bytes 0..15
        let response = try VNCAuth.response(challenge: Array(0..<16), password: "secret")
        XCTAssertEqual(hex(response), "ee22539f33a5983ec12f9c2edbc995dd")
    }

    func testVNCAuthTruncatesToEightBytes() throws {
        let challenge = Array<UInt8>(repeating: 7, count: 16)
        XCTAssertEqual(try VNCAuth.response(challenge: challenge, password: "12345678"),
                       try VNCAuth.response(challenge: challenge, password: "12345678-ignored"))
    }

    /// Plays the server side of ARD auth and checks it recovers the credentials.
    func testARDAuthRoundTrip() throws {
        // RFC 2409 Oakley group 2 (1024-bit MODP), generator 2.
        let primeHex = "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF"
        let prime = bytes(primeHex)
        let serverPrivate = BigUInt(bigEndian: try Crypto.randomBytes(128))
        let p = BigUInt(bigEndian: prime)
        let serverPublic = try BigUInt.modPow(BigUInt(2), serverPrivate, p).bigEndianBytes(count: 128)

        let reply = try ARDAuth.response(generator: 2, prime: prime, serverPublicKey: serverPublic,
                                         username: "alice", password: "pä$$word")
        XCTAssertEqual(reply.count, 128 + 128)
        let ciphertext = Array(reply[0..<128])
        let clientPublic = BigUInt(bigEndian: Array(reply[128...]))

        let shared = try BigUInt.modPow(clientPublic, serverPrivate, p).bigEndianBytes(count: 128)
        let key = Array(Insecure.MD5.hash(data: shared))
        let plain = try Crypto.ecb(algorithm: CCAlgorithm(kCCAlgorithmAES), operation: CCOperation(kCCDecrypt), key: key, data: ciphertext)
        XCTAssertEqual(cString(Array(plain[0..<64])), "alice")
        XCTAssertEqual(cString(Array(plain[64..<128])), "pä$$word")
    }

    private func cString(_ b: [UInt8]) -> String {
        String(decoding: b.prefix { $0 != 0 }, as: UTF8.self)
    }
}

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

func bytes(_ hex: String) -> [UInt8] {
    var s = hex.hasPrefix("0x") ? String(hex.dropFirst(2)) : hex
    if s.count % 2 == 1 { s = "0" + s }
    var out: [UInt8] = []
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        out.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return out
}
