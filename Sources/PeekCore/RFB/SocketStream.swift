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

    init(fd: Int32, initialCapacity: Int = 256 * 1024) {
        self.fd = fd
        self.capacity = initialCapacity
        self.buf = UnsafeMutableRawPointer.allocate(byteCount: initialCapacity, alignment: 16)
    }

    deinit {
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
            let r = recv(fd, buf + end, capacity - end, 0)
            if r > 0 {
                end += r
            } else if r == 0 {
                throw SocketError.closed
            } else {
                let e = errno
                if e == EINTR { continue }
                throw SocketError.io(String(cString: strerror(e)))
            }
        }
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
