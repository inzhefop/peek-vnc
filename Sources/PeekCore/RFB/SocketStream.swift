import CTLS
import Darwin
import Foundation

public enum SocketError: LocalizedError, Equatable {
    case resolve(String)
    case connect(String)
    case closed
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .resolve(let msg): return "Could not resolve host: \(msg)"
        case .connect(let msg): return "Could not connect: \(msg)"
        case .closed: return "The connection was closed by the server."
        case .io(let msg): return "Network error: \(msg)"
        }
    }
}

/// Blocking TCP stream with an internal read buffer.
///
/// Reads happen on exactly one thread (the client's network thread). Writes may come
/// from any thread; each `write` call is atomic with respect to other writes, so one
/// call == one RFB message.
final class SocketStream: @unchecked Sendable {
    private let fd: Int32
    private var buf: UnsafeMutableRawPointer
    private var capacity: Int
    private var start = 0
    private var end = 0
    private let writeLock = NSLock()

    // Optional encrypted channel (RSA-AES). When `receiveChannel` is set, `buf` holds decrypted
    // plaintext and raw socket bytes are staged in `raw`.
    private var sendChannel: EAXChannel?
    private var receiveChannel: EAXChannel?
    private var raw: [UInt8] = []
    private var rawStart = 0
    /// TLS session (VeNCrypt). When set, all socket I/O goes through it.
    private var tls: OpaquePointer?

    init(fd: Int32, initialCapacity: Int = 256 * 1024) {
        self.fd = fd
        self.capacity = initialCapacity
        self.buf = UnsafeMutableRawPointer.allocate(byteCount: initialCapacity, alignment: 16)
    }

    deinit {
        peek_tls_free(tls)
        Darwin.close(fd)
        buf.deallocate()
    }

    static func connect(host: String, port: Int, timeout: TimeInterval) throws -> SocketStream {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, String(port), &hints, &result)
        guard rc == 0, let first = result else {
            throw SocketError.resolve(String(cString: gai_strerror(rc)))
        }
        defer { freeaddrinfo(first) }

        var lastError = "no usable address"
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cursor {
            cursor = ai.pointee.ai_next
            let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
            if fd < 0 { continue }
            var one: Int32 = 1
            let intSize = socklen_t(MemoryLayout<Int32>.size)
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, intSize)
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, intSize)
            var rcvbuf: Int32 = 4 * 1024 * 1024
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, intSize)

            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            var err: Int32 = 0
            if Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) != 0 {
                err = errno
                if err == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let pr = poll(&pfd, 1, Int32(timeout * 1000))
                    if pr == 0 {
                        err = ETIMEDOUT
                    } else {
                        var soErr: Int32 = 0
                        var len = intSize
                        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
                        err = soErr
                    }
                }
            }
            if err == 0 {
                _ = fcntl(fd, F_SETFL, flags)
                return SocketStream(fd: fd)
            }
            lastError = String(cString: strerror(err))
            Darwin.close(fd)
        }
        throw SocketError.connect(lastError)
    }

    /// Unblocks a pending read on another thread; the stream is unusable afterwards.
    func shutdown() {
        _ = Darwin.shutdown(fd, SHUT_RDWR)
    }

    // MARK: Reading

    /// Makes sure at least `n` bytes are buffered and contiguous.
    @inline(__always)
    func ensure(_ n: Int) throws {
        if end - start >= n { return }
        try fill(n)
    }

    private func fill(_ n: Int) throws {
        if start > 0 {
            if end > start { memmove(buf, buf + start, end - start) }
            end -= start
            start = 0
        }
        if n > capacity {
            var newCapacity = capacity
            while newCapacity < n { newCapacity *= 2 }
            let newBuf = UnsafeMutableRawPointer.allocate(byteCount: newCapacity, alignment: 16)
            newBuf.copyMemory(from: buf, byteCount: end)
            buf.deallocate()
            buf = newBuf
            capacity = newCapacity
        }
        while end < n {
            if receiveChannel != nil {
                try readEncryptedFrame()
            } else {
                end += try recvSome(into: buf + end, max: capacity - end)
            }
        }
    }

    private func recvSome(into p: UnsafeMutableRawPointer, max: Int) throws -> Int {
        if let tls {
            let r = peek_tls_read(tls, p, max)
            if r > 0 { return r }
            if r == 0 { throw SocketError.closed }
            throw SocketError.io("TLS error \(r)")
        }
        while true {
            let r = recv(fd, p, max, 0)
            if r > 0 { return r }
            if r == 0 { throw SocketError.closed }
            let e = errno
            if e == EINTR { continue }
            throw SocketError.io(String(cString: strerror(e)))
        }
    }

    private func rawEnsure(_ n: Int) throws {
        if raw.count - rawStart >= n { return }
        if rawStart > 0 { raw.removeFirst(rawStart); rawStart = 0 }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while raw.count < n {
            let got = try chunk.withUnsafeMutableBytes { try recvSome(into: $0.baseAddress!, max: $0.count) }
            raw.append(contentsOf: chunk[0..<got])
        }
    }

    private func readEncryptedFrame() throws {
        guard let channel = receiveChannel else { return }
        try rawEnsure(2)
        let length = Int(raw[rawStart]) << 8 | Int(raw[rawStart + 1])
        try rawEnsure(2 + length + 16)
        let header = Array(raw[rawStart..<rawStart + 2])
        let ciphertext = Array(raw[rawStart + 2..<rawStart + 2 + length])
        let tag = Array(raw[rawStart + 2 + length..<rawStart + 2 + length + 16])
        rawStart += 2 + length + 16
        let plain = try channel.unframe(header: header, ciphertext: ciphertext, tag: tag)
        reserve(plain.count)
        plain.withUnsafeBytes { (buf + end).copyMemory(from: $0.baseAddress!, byteCount: plain.count) }
        end += plain.count
    }

    /// Makes room for `extra` more bytes after `end`.
    private func reserve(_ extra: Int) {
        guard end + extra > capacity else { return }
        var newCapacity = capacity
        while newCapacity < end + extra { newCapacity *= 2 }
        let newBuf = UnsafeMutableRawPointer.allocate(byteCount: newCapacity, alignment: 16)
        newBuf.copyMemory(from: buf, byteCount: end)
        buf.deallocate()
        buf = newBuf
        capacity = newCapacity
    }

    // MARK: Encryption

    /// DER of the TLS server's leaf certificate (after `startTLS`).
    func peerCertificate() throws -> [UInt8] {
        guard let tls else { throw SocketError.io("not a TLS connection") }
        var out = [UInt8](repeating: 0, count: 64 * 1024)
        let capacity = out.count
        var length = 0
        let status = peek_tls_peer_certificate(tls, &out, capacity, &length)
        guard status == 0, length <= capacity else { throw SocketError.io("could not read the server certificate (\(status))") }
        return Array(out.prefix(length))
    }

    /// Upgrades the connection to TLS (VeNCrypt). The server must not have sent anything past
    /// what was already consumed. The certificate is not verified.
    func startTLS(anonymous: Bool) throws {
        guard end == start, receiveChannel == nil else { throw SocketError.io("unexpected data before TLS handshake") }
        var status: Int32 = 0
        guard let t = peek_tls_create(fd, anonymous ? 1 : 0, &status) else {
            throw SocketError.io(anonymous ? "macOS does not support the anonymous TLS this server requires (\(status))"
                                           : "TLS setup failed (\(status))")
        }
        let hs = peek_tls_handshake(t)
        guard hs == 0 else {
            peek_tls_free(t)
            throw SocketError.io("TLS handshake failed (\(hs))")
        }
        writeLock.lock()
        tls = t
        writeLock.unlock()
    }

    /// Everything after this call is encrypted in both directions. Must be called on the
    /// reading thread. Already-buffered, unread bytes are reinterpreted as ciphertext.
    func enableEncryption(send: EAXChannel, receive: EAXChannel) {
        writeLock.lock()
        sendChannel = send
        writeLock.unlock()
        raw = Array(UnsafeRawBufferPointer(start: buf + start, count: end - start)) + raw[rawStart...]
        rawStart = 0
        start = 0
        end = 0
        receiveChannel = receive
    }

    /// Back to plaintext (RSA-AES "ne" variants after authentication).
    func disableEncryption() {
        writeLock.lock()
        sendChannel = nil
        writeLock.unlock()
        receiveChannel = nil
        let leftover = Array(raw[rawStart...])
        raw = []
        rawStart = 0
        reserve(leftover.count)
        leftover.withUnsafeBytes { if let b = $0.baseAddress { (buf + end).copyMemory(from: b, byteCount: leftover.count) } }
        end += leftover.count
    }

    func u8() throws -> UInt8 {
        try ensure(1)
        let v = buf.load(fromByteOffset: start, as: UInt8.self)
        start += 1
        return v
    }

    func u16() throws -> UInt16 {
        try ensure(2)
        let p = buf + start
        start += 2
        return UInt16(p.load(as: UInt8.self)) << 8 | UInt16(p.load(fromByteOffset: 1, as: UInt8.self))
    }

    func u32() throws -> UInt32 {
        try ensure(4)
        let v = UInt32(bigEndian: buf.loadUnaligned(fromByteOffset: start, as: UInt32.self))
        start += 4
        return v
    }

    func s32() throws -> Int32 {
        Int32(bitPattern: try u32())
    }

    func bytes(_ n: Int) throws -> [UInt8] {
        try withBytes(n) { Array(UnsafeRawBufferPointer(start: $0, count: n)) }
    }

    func skip(_ n: Int) throws {
        var remaining = n
        while remaining > 0 {
            let chunk = min(remaining, 64 * 1024)
            try ensure(chunk)
            start += chunk
            remaining -= chunk
        }
    }

    /// Exposes `n` contiguous buffered bytes to `body`, then consumes them.
    @inline(__always)
    func withBytes<T>(_ n: Int, _ body: (UnsafeRawPointer) throws -> T) throws -> T {
        try ensure(n)
        let p = UnsafeRawPointer(buf + start)
        let result = try body(p)
        start += n
        return result
    }

    // MARK: Writing

    func write(_ data: [UInt8]) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let channel = sendChannel else { return try sendAll(data) }
        var offset = 0
        repeat {
            let n = min(EAXChannel.maxMessage, data.count - offset)
            try sendAll(try channel.frame(Array(data[offset..<offset + n])))
            offset += n
        } while offset < data.count
    }

    private func sendAll(_ data: [UInt8]) throws {
        if let tls {
            let status = data.withUnsafeBytes { peek_tls_write(tls, $0.baseAddress, $0.count) }
            if status != 0 { throw SocketError.io("TLS error \(status)") }
            return
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let r = send(fd, base + offset, raw.count - offset, 0)
                if r < 0 {
                    let e = errno
                    if e == EINTR { continue }
                    throw SocketError.io(String(cString: strerror(e)))
                }
                offset += r
            }
        }
    }
}
