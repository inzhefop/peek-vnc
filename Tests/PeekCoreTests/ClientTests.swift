import Darwin
@testable import PeekCore
import XCTest

/// End-to-end: a scripted RFB server on a loopback socket talks to a real `VNCClient`.
final class ClientTests: XCTestCase {
    func testVNCAuthHandshakeAndUpdates() async throws {
        let server = try FakeServer { s in
            try s.write(Array("RFB 003.008\n".utf8))
            XCTAssertEqual(String(decoding: try s.bytes(12), as: UTF8.self), "RFB 003.008\n")
            try s.write([2, 30, 2]) // offers ARD and VNC auth; no username → client must pick VNC
            XCTAssertEqual(try s.u8(), 2)
            let challenge = Array<UInt8>(repeating: 0xAB, count: 16)
            try s.write(challenge)
            XCTAssertEqual(try s.bytes(16), try VNCAuth.response(challenge: challenge, password: "pw"))
            try s.write(be32(0)) // SecurityResult OK

            XCTAssertEqual(try s.u8(), 1) // ClientInit shared
            try s.write(be16(4) + be16(2) + [UInt8](repeating: 0, count: 16) + be32(4) + Array("Test".utf8))

            let pixelFormat = try s.bytes(20)
            XCTAssertEqual(pixelFormat[0], 0)
            XCTAssertEqual(Array(pixelFormat[4...7]), [32, 24, 0, 1])
            XCTAssertEqual(try s.u8(), 2) // SetEncodings
            try s.skip(1)
            let count = Int(try s.u16())
            try s.skip(count * 4)
            XCTAssertEqual(try s.bytes(10), [3, 0] + be16(0) + be16(0) + be16(4) + be16(2))

            // FramebufferUpdate: raw 2x1 at (0,0), copyrect of it to (2,1), hextile 2x1 solid bg at (0,1)
            var msg: [UInt8] = [0, 0] + be16(3)
            msg += be16(0) + be16(0) + be16(2) + be16(1) + be32(0)
            msg += [0x00, 0x00, 0xFF, 0x00, 0xFF, 0x00, 0x00, 0x00] // red, blue (B,G,R,X)
            msg += be16(2) + be16(1) + be16(2) + be16(1) + be32(1)
            msg += be16(0) + be16(0)
            msg += be16(0) + be16(1) + be16(2) + be16(1) + be32(5)
            msg += [2, 0x00, 0xFF, 0x00, 0x00] // BackgroundSpecified, green
            try s.write(msg)
            XCTAssertEqual(try s.u8(), 3) // incremental update request follows
            XCTAssertEqual(try s.u8(), 1)
            try s.skip(8)

            // Server cut text, then wait for the client's key event.
            try s.write([3, 0, 0, 0] + be32(5) + Array("hello".utf8))
            XCTAssertEqual(try s.bytes(8), [4, 1, 0, 0] + be32(0x61))
        }

        let recorder = Recorder()
        let client = VNCClient(configuration: .init(host: "127.0.0.1", port: server.port, password: "pw"))
        await MainActor.run { client.delegate = recorder }
        client.start()

        let fb = try await recorder.waitForUpdate()
        XCTAssertEqual(fb.width, 4)
        XCTAssertEqual(fb.pixel(x: 0, y: 0), 0xFFFF_0000)
        XCTAssertEqual(fb.pixel(x: 1, y: 0), 0xFF00_00FF)
        XCTAssertEqual(fb.pixel(x: 2, y: 1), 0xFFFF_0000, "CopyRect")
        XCTAssertEqual(fb.pixel(x: 3, y: 1), 0xFF00_00FF, "CopyRect")
        XCTAssertEqual(fb.pixel(x: 0, y: 1), 0xFF00_FF00, "Hextile")
        let name = await recorder.desktopName
        XCTAssertEqual(name, "Test")

        let clip = try await recorder.waitForClipboard()
        XCTAssertEqual(clip, "hello")
        client.sendKey(0x61, down: true)
        try server.wait()
        client.disconnect()
    }

    /// Extended Clipboard: caps exchange, then UTF-8 text in both directions via notify/request/provide.
    func testExtendedClipboardRoundTrip() async throws {
        typealias X = ExtendedClipboard
        let received = LockedBox<String>()
        let server = try FakeServer { s in
            func readExtended() throws -> (flags: UInt32, payload: [UInt8]) {
                XCTAssertEqual(try s.u8(), 6)
                try s.skip(3)
                let length = Int(Int32(bitPattern: try s.u32()))
                XCTAssertLessThan(length, 0, "expected an extended (negative-length) message")
                return (try s.u32(), try s.bytes(-length - 4))
            }
            try s.write(Array("RFB 003.008\n".utf8))
            _ = try s.bytes(12)
            try s.write([1, 1])
            _ = try s.u8()
            try s.write(be32(0))
            _ = try s.u8()
            try s.write(be16(4) + be16(2) + [UInt8](repeating: 0, count: 16) + be32(1) + [0x58])
            _ = try s.bytes(20)
            XCTAssertEqual(try s.u8(), 2)
            try s.skip(1)
            let encodings = try (0..<Int(try s.u16())).map { _ in Int32(bitPattern: try s.u32()) }
            XCTAssertTrue(encodings.contains(X.pseudoEncoding))
            _ = try s.bytes(10)

            try s.write(X.message(type: 3, flags: X.caps | X.text | X.request | X.peek | X.notify | X.provide,
                                  payload: be32(1 << 20)))
            let caps = try readExtended()
            XCTAssertEqual(caps.flags & X.caps, X.caps)
            XCTAssertEqual(caps.flags & X.text, X.text)

            // Remote → local: notify, client requests, server provides.
            try s.write(X.message(type: 3, flags: X.notify | X.text))
            XCTAssertEqual(try readExtended().flags, X.request | X.text)
            try s.write(X.provideMessage(type: 3, text: "héllo 👋\nzweite Zeile"))

            // Local → remote: client notifies, server requests, client provides.
            XCTAssertEqual(try readExtended().flags, X.notify | X.text)
            try s.write(X.message(type: 3, flags: X.request | X.text))
            let provided = try readExtended()
            XCTAssertEqual(provided.flags, X.provide | X.text)
            received.value = try X.decodeProvide(flags: provided.flags, payload: provided.payload)
        }

        let recorder = Recorder()
        let client = VNCClient(configuration: .init(host: "127.0.0.1", port: server.port))
        await MainActor.run { client.delegate = recorder }
        client.start()
        let clip = try await recorder.waitForClipboard()
        XCTAssertEqual(clip, "héllo 👋\nzweite Zeile")
        client.sendClipboard("Grüße ✓ 日本\nline 2")
        try server.wait()
        XCTAssertEqual(received.value, "Grüße ✓ 日本\nline 2")
        client.disconnect()
    }

    func testTypingKeyEvents() {
        let events = KeySym.typing("aB\r\n€")
        XCTAssertEqual(events.map(\.keysym), [0x61, 0x61, KeySym.shiftL, 0x42, 0x42, KeySym.shiftL,
                                               KeySym.returnKey, KeySym.returnKey, 0x0100_20AC, 0x0100_20AC])
        XCTAssertEqual(events.map(\.down), [true, false, true, true, false, false, true, false, true, false])
    }

    func testLegacyCutTextPrefersUTF8() {
        XCTAssertEqual(ExtendedClipboard.decodeLegacy(Array("Grüße ✓".utf8)), "Grüße ✓")
        XCTAssertEqual(ExtendedClipboard.decodeLegacy([0x47, 0x72, 0xFC, 0xDF, 0x65]), "Grüße") // Latin-1
    }

    func testMissingPasswordReportsCredentialsRequired() async throws {
        let server = try FakeServer { s in
            try s.write(Array("RFB 003.889\n".utf8)) // Apple's version string
            _ = try s.bytes(12)
            try s.write([1, 30])
            _ = try? s.u8() // client should hang up instead
        }
        let recorder = Recorder()
        let client = VNCClient(configuration: .init(host: "127.0.0.1", port: server.port))
        await MainActor.run { client.delegate = recorder }
        client.start()
        let error = try await recorder.waitForDisconnect()
        XCTAssertEqual(error as? VNCError, .credentialsRequired(needsUsername: true))
        try server.wait()
    }

    func testAuthFailureCarriesReason() async throws {
        let server = try FakeServer { s in
            try s.write(Array("RFB 003.008\n".utf8))
            _ = try s.bytes(12)
            try s.write([1, 2])
            _ = try s.u8()
            try s.write(Array(repeating: 0, count: 16))
            _ = try s.bytes(16)
            try s.write(be32(1) + be32(13) + Array("Wrong password".utf8.prefix(13)))
        }
        let recorder = Recorder()
        let client = VNCClient(configuration: .init(host: "127.0.0.1", port: server.port, password: "nope"))
        await MainActor.run { client.delegate = recorder }
        client.start()
        let error = try await recorder.waitForDisconnect()
        XCTAssertEqual(error as? VNCError, .authenticationFailed(reason: "Wrong passwor", needsUsername: false))
        try server.wait()
    }

    func testConnectionRefused() async throws {
        let recorder = Recorder()
        let client = VNCClient(configuration: .init(host: "127.0.0.1", port: 1, connectTimeout: 2))
        await MainActor.run { client.delegate = recorder }
        client.start()
        let error = try await recorder.waitForDisconnect()
        guard case .network? = error as? VNCError else { return XCTFail("expected network error, got \(String(describing: error))") }
    }
}

// MARK: - Helpers

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

@MainActor
final class Recorder: VNCClientDelegate {
    private(set) var desktopName = ""
    private(set) var renamedTo: String?
    private(set) var cursor: RemoteCursor?
    private var framebuffer: Framebuffer?
    private var updated = false
    private var clipboard: String?
    private var disconnected = false
    private var error: Error?

    nonisolated init() {}

    private func poll<T>(_ what: String, _ value: () -> T?) async throws -> T {
        for _ in 0..<500 {
            if let v = value() { return v }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "Recorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(what)"])
    }

    func waitForUpdate() async throws -> Framebuffer { try await poll("update") { updated ? framebuffer : nil } }
    func waitForClipboard() async throws -> String { try await poll("clipboard") { clipboard } }
    func waitForDisconnect() async throws -> Error? {
        try await poll("disconnect") { disconnected ? .some(error) : nil }
    }

    func vncClient(_ client: VNCClient, didChangePhase phase: VNCClient.Phase) {}
    func vncClient(_ client: VNCClient, didConnect desktopName: String, framebuffer: Framebuffer) {
        self.desktopName = desktopName
        self.framebuffer = framebuffer
    }
    func vncClient(_ client: VNCClient, didResize framebuffer: Framebuffer) { self.framebuffer = framebuffer }
    func vncClientDidUpdateFramebuffer(_ client: VNCClient) { updated = true }
    func vncClient(_ client: VNCClient, didUpdateCursor cursor: RemoteCursor) { self.cursor = cursor }
    func vncClient(_ client: VNCClient, didChangeDesktopName name: String) { renamedTo = name }
    func vncClient(_ client: VNCClient, didReceiveClipboard text: String) { clipboard = text }
    func vncClientDidRingBell(_ client: VNCClient) {}
    func vncClient(_ client: VNCClient, didDisconnectWithError error: Error?) {
        disconnected = true
        self.error = error
    }
}

/// Accepts one connection on 127.0.0.1 and runs `script` against it on a background thread.
final class FakeServer: @unchecked Sendable {
    let port: Int
    private let listenFD: Int32
    private let done = DispatchSemaphore(value: 0)
    private var failure: Error?

    init(script: @escaping (SocketStream) throws -> Void) throws {
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        self.listenFD = listenFD
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p -> Bool in
                bind(listenFD, p, len) == 0 && listen(listenFD, 1) == 0 && getsockname(listenFD, p, &len) == 0
            }
        }
        guard bound else { throw NSError(domain: "FakeServer", code: Int(errno)) }
        port = Int(UInt16(bigEndian: addr.sin_port))

        let fd = listenFD
        Thread { [self] in
            defer { done.signal() }
            let conn = accept(fd, nil, nil)
            guard conn >= 0 else { return }
            var one: Int32 = 1
            setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let stream = SocketStream(fd: conn)
            do { try script(stream) } catch { failure = error }
        }.start()
    }

    deinit { close(listenFD) }

    /// Waits for the script to finish and rethrows its error.
    func wait(timeout: TimeInterval = 5) throws {
        guard done.wait(timeout: .now() + timeout) == .success else {
            throw NSError(domain: "FakeServer", code: -1, userInfo: [NSLocalizedDescriptionKey: "server script timed out"])
        }
        if let failure { throw failure }
    }
}
