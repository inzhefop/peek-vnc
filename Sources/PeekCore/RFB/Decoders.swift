import CZlib
import Foundation

// RFB encoding numbers.
enum Encoding {
    static let raw: Int32 = 0
    static let copyRect: Int32 = 1
    static let hextile: Int32 = 5
    static let zrle: Int32 = 16
    static let cursor: Int32 = -239
    static let desktopSize: Int32 = -223
    static let lastRect: Int32 = -224
    static let extendedDesktopSize: Int32 = -308
}

@inline(__always)
private func loadPixel(_ p: UnsafeRawPointer, _ offset: Int) -> UInt32 {
    p.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian | Framebuffer.opaque
}

// MARK: - Raw

enum RawDecoder {
    static func decode(_ s: SocketStream, into fb: Framebuffer, _ r: PixelRect) throws {
        let rowBytes = r.width * 4
        for yy in r.y..<r.maxY {
            let dst = fb.row(yy) + r.x
            try s.withBytes(rowBytes) { src in
                for i in 0..<r.width { dst[i] = loadPixel(src, i * 4) }
            }
        }
    }
}

// MARK: - Hextile

enum HextileDecoder {
    static func decode(_ s: SocketStream, into fb: Framebuffer, _ r: PixelRect) throws {
        var bg = Framebuffer.opaque
        var fg = UInt32(0xFFFF_FFFF)
        for ty in stride(from: r.y, to: r.maxY, by: 16) {
            let th = min(16, r.maxY - ty)
            for tx in stride(from: r.x, to: r.maxX, by: 16) {
                let tw = min(16, r.maxX - tx)
                let sub = try s.u8()
                if sub & 1 != 0 {
                    try RawDecoder.decode(s, into: fb, PixelRect(x: tx, y: ty, width: tw, height: th))
                    continue
                }
                if sub & 2 != 0 { bg = try s.withBytes(4) { loadPixel($0, 0) } }
                fb.fill(x: tx, y: ty, width: tw, height: th, color: bg)
                if sub & 4 != 0 { fg = try s.withBytes(4) { loadPixel($0, 0) } }
                if sub & 8 != 0 {
                    let count = Int(try s.u8())
                    let colored = sub & 16 != 0
                    let stride = colored ? 6 : 2
                    try s.withBytes(count * stride) { p in
                        for i in 0..<count {
                            var o = i * stride
                            var color = fg
                            if colored { color = loadPixel(p, o); o += 4 }
                            let xy = p.load(fromByteOffset: o, as: UInt8.self)
                            let wh = p.load(fromByteOffset: o + 1, as: UInt8.self)
                            let sx = Int(xy >> 4), sy = Int(xy & 15)
                            let sw = Int(wh >> 4) + 1, sh = Int(wh & 15) + 1
                            // Clip to the tile so a bad server can't paint outside the rect.
                            fb.fill(x: tx + sx, y: ty + sy, width: min(sw, tw - sx), height: min(sh, th - sy), color: color)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - ZRLE

/// Persistent zlib inflate stream (one per connection for ZRLE, as the spec requires).
final class Inflater {
    private let strm: UnsafeMutablePointer<z_stream>
    private(set) var output: UnsafeMutablePointer<UInt8>
    private var capacity: Int
    private(set) var count = 0

    init() throws {
        strm = .allocate(capacity: 1)
        strm.initialize(to: z_stream())
        capacity = 1 << 20
        output = .allocate(capacity: capacity)
        let rc = inflateInit_(strm, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else { throw VNCError.protocolError("zlib init failed (\(rc))") }
    }

    deinit {
        inflateEnd(strm)
        strm.deallocate()
        output.deallocate()
    }

    func resetOutput() { count = 0 }

    /// Inflates `n` bytes from `input`, appending to `output`.
    func feed(_ input: UnsafeRawPointer, _ n: Int) throws {
        guard n > 0 else { return }
        strm.pointee.next_in = UnsafeMutablePointer(mutating: input.assumingMemoryBound(to: Bytef.self))
        strm.pointee.avail_in = uInt(n)
        repeat {
            if capacity - count < 64 * 1024 { grow() }
            let availOut = capacity - count
            strm.pointee.next_out = output + count
            strm.pointee.avail_out = uInt(availOut)
            let rc = inflate(strm, Z_SYNC_FLUSH)
            count += availOut - Int(strm.pointee.avail_out)
            if rc == Z_STREAM_END { break }
            if rc == Z_BUF_ERROR && strm.pointee.avail_in == 0 { break }
            guard rc == Z_OK || rc == Z_BUF_ERROR else {
                let msg = strm.pointee.msg.map { String(cString: $0) } ?? "code \(rc)"
                throw VNCError.protocolError("zlib: \(msg)")
            }
        } while strm.pointee.avail_in > 0 || strm.pointee.avail_out == 0
    }

    private func grow() {
        let newCapacity = capacity * 2
        let newOutput = UnsafeMutablePointer<UInt8>.allocate(capacity: newCapacity)
        newOutput.update(from: output, count: count)
        output.deallocate()
        output = newOutput
        capacity = newCapacity
    }
}

struct ByteReader {
    let base: UnsafePointer<UInt8>
    let count: Int
    var pos = 0

    @inline(__always)
    func need(_ n: Int) throws {
        if pos + n > count { throw VNCError.protocolError("ZRLE data truncated") }
    }

    @inline(__always)
    mutating func u8() throws -> UInt8 {
        try need(1)
        defer { pos += 1 }
        return base[pos]
    }

    /// ZRLE compressed pixel: 3 bytes (B, G, R) for our 32bpp/depth-24 format.
    @inline(__always)
    mutating func cpixel() throws -> UInt32 {
        try need(3)
        defer { pos += 3 }
        return UInt32(base[pos]) | UInt32(base[pos + 1]) << 8 | UInt32(base[pos + 2]) << 16 | Framebuffer.opaque
    }

    @inline(__always)
    mutating func runLength() throws -> Int {
        var len = 1
        while true {
            let b = try u8()
            len += Int(b)
            if b != 255 { return len }
        }
    }
}

final class ZRLEDecoder {
    private let inflater: Inflater
    private var palette = [UInt32](repeating: Framebuffer.opaque, count: 128)

    init() throws {
        inflater = try Inflater()
    }

    func decode(_ s: SocketStream, into fb: Framebuffer, _ r: PixelRect) throws {
        let length = Int(try s.u32())
        inflater.resetOutput()
        var remaining = length
        while remaining > 0 {
            let chunk = min(remaining, 256 * 1024)
            try s.withBytes(chunk) { try inflater.feed($0, chunk) }
            remaining -= chunk
        }
        var reader = ByteReader(base: inflater.output, count: inflater.count)
        try decodeTiles(&reader, into: fb, r)
    }

    /// Decodes already-inflated ZRLE tile data.
    func decodeTiles(_ rd: inout ByteReader, into fb: Framebuffer, _ r: PixelRect) throws {
        for ty in stride(from: 0, to: r.height, by: 64) {
            let th = min(64, r.height - ty)
            for tx in stride(from: 0, to: r.width, by: 64) {
                let tw = min(64, r.width - tx)
                try decodeTile(&rd, fb, ox: r.x + tx, oy: r.y + ty, tw: tw, th: th)
            }
        }
    }

    private func decodeTile(_ rd: inout ByteReader, _ fb: Framebuffer, ox: Int, oy: Int, tw: Int, th: Int) throws {
        let sub = Int(try rd.u8())
        let total = tw * th

        @inline(__always)
        func writeRun(_ color: UInt32, _ n: Int, _ i: inout Int) {
            var left = n
            while left > 0 {
                let row = i / tw, col = i % tw
                let len = min(left, tw - col)
                (fb.row(oy + row) + ox + col).update(repeating: color, count: len)
                i += len
                left -= len
            }
        }

        switch sub {
        case 0: // raw
            try rd.need(total * 3)
            for row in 0..<th {
                let dst = fb.row(oy + row) + ox
                for col in 0..<tw { dst[col] = try rd.cpixel() }
            }
        case 1: // solid
            fb.fill(x: ox, y: oy, width: tw, height: th, color: try rd.cpixel())
        case 2...16: // packed palette
            for i in 0..<sub { palette[i] = try rd.cpixel() }
            let bits = sub == 2 ? 1 : (sub <= 4 ? 2 : 4)
            let mask = (1 << bits) - 1
            for row in 0..<th {
                let dst = fb.row(oy + row) + ox
                var byte = 0, avail = 0
                for col in 0..<tw {
                    if avail == 0 { byte = Int(try rd.u8()); avail = 8 }
                    avail -= bits
                    dst[col] = palette[(byte >> avail) & mask]
                }
            }
        case 128: // plain RLE
            var i = 0
            while i < total {
                let color = try rd.cpixel()
                let run = try rd.runLength()
                guard i + run <= total else { throw VNCError.protocolError("ZRLE run overflows tile") }
                writeRun(color, run, &i)
            }
        case 130...255: // palette RLE
            let size = sub - 128
            for i in 0..<size { palette[i] = try rd.cpixel() }
            var i = 0
            while i < total {
                let index = Int(try rd.u8())
                let run = index & 128 != 0 ? try rd.runLength() : 1
                guard i + run <= total else { throw VNCError.protocolError("ZRLE run overflows tile") }
                writeRun(palette[index & 127], run, &i)
            }
        default:
            throw VNCError.protocolError("Invalid ZRLE subencoding \(sub)")
        }
    }
}
