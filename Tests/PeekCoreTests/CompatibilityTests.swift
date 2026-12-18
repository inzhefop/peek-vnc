import AppKit
import CZlib
@testable import PeekCore
import XCTest

/// Persistent deflate stream (mirrors a server's per-connection zlib stream).
final class Deflater {
    private var strm = z_stream()
    init() { deflateInit_(&strm, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) }
    deinit { deflateEnd(&strm) }
    func compress(_ input: [UInt8]) -> [UInt8] {
        var inBuf = input
        var out = [UInt8](repeating: 0, count: input.count + 1024)
        let outCount = out.count
        inBuf.withUnsafeMutableBufferPointer { i in
            out.withUnsafeMutableBufferPointer { o in
                strm.next_in = i.baseAddress; strm.avail_in = uInt(i.count)
                strm.next_out = o.baseAddress; strm.avail_out = uInt(outCount)
                deflate(&strm, Z_SYNC_FLUSH)
            }
        }
        return Array(out.prefix(outCount - Int(strm.avail_out)))
    }
}

func compactLength(_ n: Int) -> [UInt8] {
    if n < 128 { return [UInt8(n)] }
    if n < 16384 { return [UInt8(n & 0x7F) | 0x80, UInt8(n >> 7)] }
    return [UInt8(n & 0x7F) | 0x80, UInt8((n >> 7) & 0x7F) | 0x80, UInt8(n >> 14)]
}

func rectHeader(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ enc: Int32) -> [UInt8] {
    be16(UInt16(x)) + be16(UInt16(y)) + be16(UInt16(w)) + be16(UInt16(h)) + be32(UInt32(bitPattern: enc))
}

final class CompatibilityTests: XCTestCase {
    /// Runs handshake (`auth` does everything after the version exchange through SecurityResult),
    /// then sends `update` as the first FramebufferUpdate and returns the client's framebuffer.
    private func session(version: String = "RFB 003.008\n", width: Int, height: Int,
                         username: String? = nil, password: String? = nil,
                         tightCaps: Bool = false,
                         auth: @escaping (SocketStream) throws -> Void,
                         update: @escaping () -> [UInt8],
                         after: @escaping (SocketStream) throws -> Void = { _ in }) async throws -> (Framebuffer, Recorder) {
        let server = try FakeServer { s in
            try s.write(Array(version.utf8))
            XCTAssertEqual(String(decoding: try s.bytes(12), as: UTF8.self), "RFB 003.008\n")
            try auth(s)
            XCTAssertEqual(try s.u8(), 1)
            var initMsg = be16(UInt16(width)) + be16(UInt16(height)) + [UInt8](repeating: 0, count: 16) + be32(1) + [0x58]
            if tightCaps { initMsg += be16(1) + be16(2) + be16(1) + be16(0) + [UInt8](repeating: 0x41, count: 4 * 16) }
            try s.write(initMsg)
            _ = try s.bytes(20)
            _ = try s.u8(); try s.skip(1)
            try s.skip(Int(try s.u16()) * 4)
            _ = try s.bytes(10)
            try s.write(update())
            _ = try s.bytes(10)
            try after(s)
        }
        let recorder = Recorder()
        let client = VNCClient(configuration: .init(host: "127.0.0.1", port: server.port, username: username, password: password))
        await MainActor.run { client.delegate = recorder }
        client.start()
        let fb = try await recorder.waitForUpdate()
        try server.wait()
        client.disconnect()
        return (fb, recorder)
    }

    private let noAuth: (SocketStream) throws -> Void = { s in
        try s.write([1, 1])
        _ = try s.u8()
        try s.write(be32(0))
    }

    func testRealVNC5VersionAndRRE() async throws {
        let (fb, _) = try await session(version: "RFB 005.000\n", width: 8, height: 8, auth: noAuth) {
            var m: [UInt8] = [0, 0] + be16(2)
            // RRE: bg red, one subrect blue at (1,1) 2x2
            m += rectHeader(0, 0, 4, 4, 2) + be32(1) + [0, 0, 0xFF, 0] + [0xFF, 0, 0, 0] + be16(1) + be16(1) + be16(2) + be16(2)
            // CoRRE: bg green, subrect white at (0,0) 1x1, plus an out-of-rect subrect that must be clipped
            m += rectHeader(4, 4, 4, 4, 4) + be32(2) + [0, 0xFF, 0, 0] + [0xFF, 0xFF, 0xFF, 0, 0, 0, 1, 1] + [0, 0, 0, 0, 3, 3, 200, 200]
            return m
        }
        XCTAssertEqual(fb.pixel(x: 0, y: 0), 0xFFFF_0000)
        XCTAssertEqual(fb.pixel(x: 2, y: 2), 0xFF00_00FF)
        XCTAssertEqual(fb.pixel(x: 4, y: 4), 0xFFFF_FFFF)
        XCTAssertEqual(fb.pixel(x: 7, y: 7), 0xFF00_0000)
        XCTAssertEqual(fb.pixel(x: 5, y: 5), 0xFF00_FF00)
    }

    func testZlibEncoding() async throws {
        let (fb, _) = try await session(width: 4, height: 1, auth: noAuth) {
            let pixels: [UInt8] = [1, 2, 3, 0, 4, 5, 6, 0, 7, 8, 9, 0, 10, 11, 12, 0]
            let z = Deflater().compress(pixels)
            return [0, 0] + be16(1) + rectHeader(0, 0, 4, 1, 6) + be32(UInt32(z.count)) + z
        }
        XCTAssertEqual(fb.pixel(x: 0, y: 0), 0xFF03_0201)
        XCTAssertEqual(fb.pixel(x: 3, y: 0), 0xFF0C_0B0A)
    }

    func testTightModes() async throws {
        let jpeg: [UInt8] = {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 3,
                                       hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            for y in 0..<8 { for x in 0..<8 { rep.setColor(NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1), atX: x, y: y) } }
            return Array(rep.representation(using: .jpeg, properties: [.compressionFactor: 1.0])!)
        }()
        let (fb, _) = try await session(width: 16, height: 16, auth: noAuth) {
            let d0 = Deflater(), d1 = Deflater(), d2 = Deflater()
            var m: [UInt8] = [0, 0] + be16(6)
            // fill: red TPIXEL (R,G,B)
            m += rectHeader(0, 0, 2, 2, 7) + [0x80, 0xFF, 0, 0]
            // basic copy, small (< 12 bytes → raw): 2x1 green, blue
            m += rectHeader(2, 0, 2, 1, 7) + [0x00, 0, 0xFF, 0, 0, 0, 0xFF]
            // basic copy compressed on stream 1 (with filter byte 0): 4x1
            let copy: [UInt8] = [10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120]
            let zc = d1.compress(copy)
            m += rectHeader(4, 0, 4, 1, 7) + [0x50, 0] + compactLength(zc.count) + zc
            // palette 2 colours, 16x1 → 2 bytes (raw, < 12): white/black alternating 0xAA 0xAA
            m += rectHeader(0, 2, 16, 1, 7) + [0x40, 1, 1, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0xAA, 0xAA]
            // gradient, 4x4 of constant (5,6,7): first pixel delta (5,6,7) rest zero-ish via prediction
            var grad = [UInt8](repeating: 0, count: 4 * 4 * 3)
            // Reconstruct a constant image: only the very first pixel carries the value; for x>0,y=0
            // prediction = left; for y>0,x=0 prediction = up; else left+up-upleft = c. So all deltas 0.
            grad[0] = 5; grad[1] = 6; grad[2] = 7
            let zg = d2.compress(grad)
            m += rectHeader(0, 4, 4, 4, 7) + [0x60, 2] + compactLength(zg.count) + zg
            _ = d0
            // JPEG 8x8 blue
            m += rectHeader(8, 8, 8, 8, 7) + [0x90] + compactLength(jpeg.count) + jpeg
            return m
        }
        XCTAssertEqual(fb.pixel(x: 1, y: 1), 0xFFFF_0000, "fill")
        XCTAssertEqual(fb.pixel(x: 2, y: 0), 0xFF00_FF00, "copy raw")
        XCTAssertEqual(fb.pixel(x: 3, y: 0), 0xFF00_00FF, "copy raw")
        XCTAssertEqual(fb.pixel(x: 4, y: 0), 0xFF0A_141E, "copy zlib")
        XCTAssertEqual(fb.pixel(x: 7, y: 0), 0xFF64_6E78, "copy zlib")
        XCTAssertEqual(fb.pixel(x: 0, y: 2), 0xFF00_0000, "palette bit 1 → black")
        XCTAssertEqual(fb.pixel(x: 1, y: 2), 0xFFFF_FFFF, "palette bit 0 → white")
        XCTAssertEqual(fb.pixel(x: 3, y: 7), 0xFF05_0607, "gradient")
        let jpegPixel = fb.pixel(x: 12, y: 12)
        XCTAssertEqual(jpegPixel >> 24, 0xFF)
        XCTAssertGreaterThan(jpegPixel & 0xFF, 0xE0, "JPEG blue")
        XCTAssertLessThan((jpegPixel >> 16) & 0xFF, 0x20, "JPEG red")
    }

    func testTightSecurityWithTunnelsAndCapabilities() async throws {
        let (fb, _) = try await session(width: 2, height: 2, password: "pw", tightCaps: true, auth: { s in
            try s.write([1, 16])
            XCTAssertEqual(try s.u8(), 16)
            try s.write(be32(1) + [UInt8](repeating: 0, count: 16)) // one tunnel
            XCTAssertEqual(try s.u32(), 0) // NOTUNNEL
            try s.write(be32(1) + be32(2) + Array("STDVVNCAUTH_".utf8)) // VNC auth only
            XCTAssertEqual(try s.u32(), 2)
            let challenge = [UInt8](repeating: 1, count: 16)
            try s.write(challenge)
            XCTAssertEqual(try s.bytes(16), try VNCAuth.response(challenge: challenge, password: "pw"))
            try s.write(be32(0))
        }, update: { [0, 0] + be16(1) + rectHeader(0, 0, 2, 2, 7) + [0x80, 1, 2, 3] })
        XCTAssertEqual(fb.pixel(x: 1, y: 1), 0xFF01_0203)
    }

    func testVeNCryptPlain() async throws {
        let (fb, _) = try await session(width: 1, height: 1, username: "me", password: "secret", auth: { s in
            try s.write([1, 19])
            XCTAssertEqual(try s.u8(), 19)
            try s.write([0, 2])
            XCTAssertEqual(try s.bytes(2), [0, 2])
            try s.write([0, 2] + be32(256) + be32(1)) // Plain, None
            XCTAssertEqual(try s.u32(), 256, "client prefers credentials over None when it has them")
            XCTAssertEqual(try s.u32(), 2)
            XCTAssertEqual(try s.u32(), 6)
            XCTAssertEqual(String(decoding: try s.bytes(2), as: UTF8.self), "me")
            XCTAssertEqual(String(decoding: try s.bytes(6), as: UTF8.self), "secret")
            try s.write(be32(0))
        }, update: { [0, 0] + be16(1) + rectHeader(0, 0, 1, 1, 0) + [9, 9, 9, 0] })
        XCTAssertEqual(fb.pixel(x: 0, y: 0), 0xFF09_0909)
    }

    func testVeNCryptPlainWithoutUsernameAsksForCredentials() async throws {
        let server = try FakeServer { s in
            try s.write(Array("RFB 003.008\n".utf8)); _ = try s.bytes(12)
            try s.write([1, 19]); _ = try s.u8()
            try s.write([0, 2]); _ = try s.bytes(2)
            try s.write([0, 1] + be32(262))
            _ = try? s.u8()
        }
        let recorder = Recorder()
        let client = VNCClient(configuration: .init(host: "127.0.0.1", port: server.port))
        await MainActor.run { client.delegate = recorder }
        client.start()
        let error = try await recorder.waitForDisconnect()
        XCTAssertEqual(error as? VNCError, .credentialsRequired(needsUsername: true))
        try server.wait()
    }

    func testUnsupportedSecurityTypesAreNamed() async throws {
        let server = try FakeServer { s in
            try s.write(Array("RFB 003.008\n".utf8)); _ = try s.bytes(12)
            try s.write([2, 13, 113])
            _ = try? s.u8()
        }
        let recorder = Recorder()
        let client = VNCClient(configuration: .init(host: "127.0.0.1", port: server.port))
        await MainActor.run { client.delegate = recorder }
        client.start()
        let error = try await recorder.waitForDisconnect()
        let message = (error as? VNCError)?.errorDescription ?? ""
        XCTAssertTrue(message.contains("RealVNC proprietary"), message)
        XCTAssertTrue(message.contains("MS-Logon"), message)
        try server.wait()
    }

    func testDesktopNameAndXCursor() async throws {
        let (_, recorder) = try await session(width: 2, height: 2, auth: noAuth, update: {
            var m: [UInt8] = [0, 0] + be16(2)
            m += rectHeader(0, 0, 0, 0, -307) + be32(5) + Array("Renamed".utf8.prefix(5))
            m += rectHeader(1, 0, 2, 1, -240) + [255, 0, 0, 0, 0, 255] + [0b1000_0000] + [0b1100_0000]
            return m
        })
        let name = await recorder.renamedTo
        XCTAssertEqual(name, "Renam")
        let cursor = await recorder.cursor
        XCTAssertEqual(cursor?.rgba, [255, 0, 0, 255, 0, 0, 255, 255])
        XCTAssertEqual(cursor?.hotspotX, 1)
    }
}
