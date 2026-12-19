@testable import PeekCore
import ImageIO
import XCTest

final class StorageTests: XCTestCase {
    func testParseAddress() {
        XCTAssertTrue(Endpoint.parseAddress("host") == ("host", nil))
        XCTAssertTrue(Endpoint.parseAddress(" host:5901 ") == ("host", 5901))
        XCTAssertTrue(Endpoint.parseAddress("host:1") == ("host", 5901), "VNC display number")
        XCTAssertTrue(Endpoint.parseAddress("[fe80::1]:5902") == ("fe80::1", 5902))
        XCTAssertTrue(Endpoint.parseAddress("fe80::1") == ("fe80::1", nil))
    }

    func testAddressFormatting() {
        XCTAssertEqual(Endpoint(host: "mac.local").address, "mac.local")
        XCTAssertEqual(Endpoint(host: "mac.local", port: 5901).address, "mac.local:5901")
        XCTAssertEqual(Endpoint(host: "::1", port: 5901).address, "[::1]:5901")
    }

    @MainActor
    func testStorePersistsAndReorders() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("endpoints.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = EndpointStore(fileURL: url)
        let a = Endpoint(name: "A", host: "a"), b = Endpoint(name: "B", host: "b"), c = Endpoint(name: "C", host: "c")
        [a, b, c].forEach(store.save)
        store.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertEqual(store.endpoints.map(\.name), ["B", "C", "A"])

        var edited = b
        edited.port = 5902
        store.save(edited)
        store.delete(c.id)

        let reloaded = EndpointStore(fileURL: url)
        XCTAssertEqual(reloaded.endpoints.map(\.name), ["B", "A"])
        XCTAssertEqual(reloaded.endpoint(b.id)?.port, 5902)
    }

    func testDecodesOlderFileWithMissingFields() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","host":"old"}"#
        let e = try JSONDecoder().decode(Endpoint.self, from: Data(json.utf8))
        XCTAssertEqual(e.port, 5900)
        XCTAssertEqual(e.scaling, .fit)
        XCTAssertEqual(e.symbol, Endpoint.defaultSymbol)
        XCTAssertEqual(e.tint, .blue)
    }

    func testIconRoundTripsAndUnknownTintFallsBack() throws {
        var e = Endpoint(host: "h")
        e.symbol = "server.rack"
        e.tint = .orange
        let decoded = try JSONDecoder().decode(Endpoint.self, from: JSONEncoder().encode(e))
        XCTAssertEqual(decoded.symbol, "server.rack")
        XCTAssertEqual(decoded.tint, .orange)
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","host":"h","tint":"chartreuse"}"#
        XCTAssertEqual(try JSONDecoder().decode(Endpoint.self, from: Data(json.utf8)).tint, .blue)
    }

    func testScreenPreviewSavesDownscaledJPEG() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("peek-previews-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var store = ScreenPreviewStore(directory: dir)
        store.maxDimension = 100
        let fb = Framebuffer(width: 400, height: 200)
        fb.fill(x: 0, y: 0, width: 400, height: 200, color: 0xFFFF_0000) // red
        let id = UUID()
        try store.save(fb, for: id)
        try store.save(fb, for: id) // replacing an existing preview works too

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(store.url(for: id) as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 100)
        XCTAssertEqual(image.height, 50)
        let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: -50, y: -25, width: 100, height: 50))
        let px = ctx.data!.assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(px[0], 230, "red")
        XCTAssertLessThan(px[1], 25)
        XCTAssertLessThan(px[2], 25)

        store.delete(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: id).path))
    }

    func testKeychainRoundTrip() throws {
        let keychain = KeychainStore(service: "com.peekvnc.tests.\(UUID().uuidString)")
        let id = UUID()
        defer { keychain.deletePassword(for: id) }
        XCTAssertNil(keychain.password(for: id))
        try keychain.setPassword("first", for: id, label: "test")
        try keychain.setPassword("sécond", for: id, label: "test")
        XCTAssertEqual(keychain.password(for: id), "sécond")
        XCTAssertTrue(keychain.hasPassword(for: id))
        keychain.deletePassword(for: id)
        XCTAssertNil(keychain.password(for: id))
    }

    func testKeySyms() {
        XCTAssertEqual(KeySym.character("a"), 0x61)
        XCTAssertEqual(KeySym.character("é"), 0xE9)
        XCTAssertEqual(KeySym.character("€"), 0x0100_20AC)
        XCTAssertNil(KeySym.character(Unicode.Scalar(0xF700)!))
        XCTAssertEqual(KeySym.special(keyCode: 36), KeySym.returnKey)
        XCTAssertEqual(KeySym.modifier(keyCode: 55, command: .superKey), KeySym.superL)
        XCTAssertEqual(KeySym.modifier(keyCode: 55, command: .control), KeySym.controlL)
    }
}

final class QualityTests: XCTestCase {
    func testEncodingPreferencesPerQuality() {
        let lossless = VNCClient.encodings(for: .lossless)
        XCTAssertEqual(lossless.first, 16, "ZRLE first")
        XCTAssertFalse(lossless.contains { (-32 ... -23).contains($0) }, "no JPEG quality → Tight stays lossless")

        let balanced = VNCClient.encodings(for: .balanced)
        XCTAssertEqual(balanced.first, 7, "Tight first")
        XCTAssertTrue(balanced.contains(-24), "JPEG quality 8")
        XCTAssertTrue(VNCClient.encodings(for: .lowBandwidth).contains(-27), "JPEG quality 5")

        for q in PictureQuality.allCases {
            let message = VNCClient.setEncodingsMessage(q)
            XCTAssertEqual(Int(message[2]) << 8 | Int(message[3]), VNCClient.encodings(for: q).count)
            XCTAssertEqual(message.count, 4 + 4 * VNCClient.encodings(for: q).count)
        }
    }

    func testOlderEndpointsDefaultToBalanced() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","host":"old"}"#
        let e = try JSONDecoder().decode(Endpoint.self, from: Data(json.utf8))
        XCTAssertEqual(e.quality, .balanced)
        XCTAssertEqual(e.trustedServerKeys, [])
    }
}
