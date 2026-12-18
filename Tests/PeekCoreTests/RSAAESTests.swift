import CryptoKit
@testable import PeekCore
import Security
import XCTest

final class RSAAESTests: XCTestCase {
    func testCMACMatchesRFC4493() throws {
        let eax = try AESEAX(key: bytes("2b7e151628aed2a6abf7158809cf4f3c"))
        XCTAssertEqual(hex(try eax.cmac([])), "bb1d6929e95937287fa37d129b756746")
        XCTAssertEqual(hex(try eax.cmac(bytes("6bc1bee22e409f96e93d7e117393172a"))), "070a16b46b4d4144f79bdd9dd04a287c")
        XCTAssertEqual(hex(try eax.cmac(bytes("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411"))),
                       "dfa66747de9ae63030ca32611497c827")
    }

    func testEAXMatchesPaperVectors() throws {
        let vectors: [(key: String, nonce: String, header: String, msg: String, out: String)] = [
            ("233952DEE4D5ED5F9B9C6D6FF80FF478", "62EC67F9C3A4A407FCB2A8C49031A8B3", "6BFB914FD07EAE6B", "",
             "E037830E8389F27B025A2D6527E79D01"),
            ("91945D3F4DCBEE0BF45EF52255F095A4", "BECAF043B0A23D843194BA972C66DEBD", "FA3BFD4806EB53FA", "F7FB",
             "19DD5C4C9331049D0BDAB0277408F67967E5"),
            ("01F74AD64077F2E704C0F60ADA3DD523", "70C3DB4F0D26368400A10ED05D2BFF5E", "234A3463C1264AC6", "1A47CB4933",
             "D851D5BAE03A59F238A23E39199DC9266626C40F80"),
        ]
        for v in vectors {
            let eax = try AESEAX(key: bytes(v.key))
            let (c, tag) = try eax.seal(nonce: bytes(v.nonce), header: bytes(v.header), plaintext: bytes(v.msg))
            XCTAssertEqual(hex(c + tag), v.out.lowercased())
            XCTAssertEqual(try eax.open(nonce: bytes(v.nonce), header: bytes(v.header), ciphertext: c, tag: tag), bytes(v.msg))
            var bad = tag
            bad[0] ^= 1
            XCTAssertThrowsError(try eax.open(nonce: bytes(v.nonce), header: bytes(v.header), ciphertext: c, tag: bad))
        }
    }

    func testRSAAESHandshakeEndToEnd() async throws {
        try await runRSAAES(type: 129, subtype: 1)
    }

    func testRSAAES128PasswordOnly() async throws {
        try await runRSAAES(type: 5, subtype: 2)
    }

    func testRSAAESUnencryptedVariant() async throws {
        try await runRSAAES(type: 6, subtype: 1)
    }

    /// Server side written straight from the spec (independently of `RSAAESAuth`).
    private func runRSAAES(type: UInt8, subtype: UInt8) async throws {
        let bits = RSAAESAuth.keyBits(type)
        let encrypted = RSAAESAuth.isAllEncrypted(type)
        func h(_ d: [UInt8]) -> [UInt8] { bits == 128 ? Array(Insecure.SHA1.hash(data: d)) : Array(SHA256.hash(data: d)) }

        let key = try RSAKeys.generate(bits: 2048)
        let serverMsg = be32(2048) + key.modulus + key.exponent

        // First contact: the client must stop at the unknown key, before sending anything secret.
        let probe = try FakeServer { s in
            try s.write(Array("RFB 003.008\n".utf8))
            _ = try s.bytes(12)
            try s.write([1, type])
            XCTAssertEqual(try s.u8(), type)
            try s.write(serverMsg)
            XCTAssertThrowsError(try s.u8(), "client should hang up without replying")
        }
        let probeRecorder = Recorder()
        let probeClient = VNCClient(configuration: .init(host: "127.0.0.1", port: probe.port, username: "pi", password: "raspberry"))
        await MainActor.run { probeClient.delegate = probeRecorder }
        probeClient.start()
        guard case .serverIdentityUnverified(let identity)? = try await probeRecorder.waitForDisconnect() as? VNCError else {
            return XCTFail("expected an identity prompt")
        }
        try probe.wait()
        XCTAssertFalse(identity.changed)
        XCTAssertEqual(identity.sha256, hex(Array(SHA256.hash(data: serverMsg))))
        XCTAssertEqual(identity.fingerprint, hex(Array(Insecure.SHA1.hash(data: serverMsg).prefix(8))).enumerated()
            .map { ($0.offset > 0 && $0.offset % 2 == 0 ? "-" : "") + String($0.element) }.joined())

        let server = try FakeServer { s in
            try s.write(Array("RFB 003.008\n".utf8))
            _ = try s.bytes(12)
            try s.write([3, 2, type, 30]) // also offers VNC + ARD; client should prefer RSA-AES
            XCTAssertEqual(try s.u8(), type)
            try s.write(serverMsg)

            let clientBits = Int(try s.u32())
            let clientLen = clientBits / 8
            let cn = try s.bytes(clientLen), ce = try s.bytes(clientLen)
            let clientMsg = be32(UInt32(clientBits)) + cn + ce
            let clientKey = try RSAKeys.publicKey(modulus: cn, exponent: ce, bits: clientBits)

            let encLen = Int(try s.u16())
            let clientRandom = try RSAKeys.decrypt(try s.bytes(encLen), with: key.privateKey)
            XCTAssertEqual(clientRandom.count, bits / 8)
            let serverRandom = try Crypto.randomBytes(bits / 8)
            let encServerRandom = try RSAKeys.encrypt(serverRandom, with: clientKey)
            try s.write(be16(UInt16(encServerRandom.count)) + encServerRandom)

            // Server sends with H(clientRandom‖serverRandom), receives with H(serverRandom‖clientRandom).
            let send = try EAXChannel(key: Array(h(clientRandom + serverRandom).prefix(bits / 8)))
            let recv = try EAXChannel(key: Array(h(serverRandom + clientRandom).prefix(bits / 8)))
            s.enableEncryption(send: send, receive: recv)

            try s.write(h(serverMsg + clientMsg))
            XCTAssertEqual(try s.bytes(bits == 128 ? 20 : 32), h(clientMsg + serverMsg), "client hash")
            try s.write([subtype])
            let userLen = Int(try s.u8())
            let user = String(decoding: try s.bytes(userLen), as: UTF8.self)
            let passLen = Int(try s.u8())
            let pass = String(decoding: try s.bytes(passLen), as: UTF8.self)
            XCTAssertEqual(user, subtype == 1 ? "pi" : "")
            XCTAssertEqual(pass, "raspberry")
            if !encrypted { s.disableEncryption() }

            try s.write(be32(0))
            XCTAssertEqual(try s.u8(), 1)
            // A big ServerInit + raw update to exercise multi-frame messages.
            try s.write(be16(100) + be16(100) + [UInt8](repeating: 0, count: 16) + be32(2) + Array("Pi".utf8))
            _ = try s.bytes(20)
            _ = try s.u8(); try s.skip(1)
            try s.skip(Int(try s.u16()) * 4)
            _ = try s.bytes(10)
            var update: [UInt8] = [0, 0] + be16(1) + be16(0) + be16(0) + be16(100) + be16(100) + be32(0)
            for i in 0..<(100 * 100) { update += [UInt8(i & 0xFF), 0x10, 0x20, 0] }
            try s.write(update)
            _ = try s.bytes(10)
        }

        let recorder = Recorder()
        let client = VNCClient(configuration: .init(host: "127.0.0.1", port: server.port, username: "pi", password: "raspberry",
                                                    trustedServerKeys: [identity.pin]))
        await MainActor.run { client.delegate = recorder }
        client.start()
        let fb = try await recorder.waitForUpdate()
        XCTAssertEqual(fb.width, 100)
        XCTAssertEqual(fb.pixel(x: 99, y: 99), 0xFF20_100F) // i = 9999 → 0x0F
        let name = await recorder.desktopName
        XCTAssertEqual(name, "Pi")
        try server.wait()
        client.disconnect()
    }
}

extension RSAAESTests {
    func testChangedKeyIsFlagged() async throws {
        let key = try RSAKeys.generate(bits: 2048)
        let server = try FakeServer { s in
            try s.write(Array("RFB 003.008\n".utf8)); _ = try s.bytes(12)
            try s.write([1, 129]); _ = try s.u8()
            try s.write(be32(2048) + key.modulus + key.exponent)
            _ = try? s.u8()
        }
        let recorder = Recorder()
        let client = VNCClient(configuration: .init(host: "127.0.0.1", port: server.port, password: "x",
                                                    trustedServerKeys: ["rsa:" + String(repeating: "0", count: 64)]))
        await MainActor.run { client.delegate = recorder }
        client.start()
        guard case .serverIdentityUnverified(let identity)? = try await recorder.waitForDisconnect() as? VNCError else {
            return XCTFail("expected an identity prompt")
        }
        XCTAssertTrue(identity.changed)
        try server.wait()
    }
}
