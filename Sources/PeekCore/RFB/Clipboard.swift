import CZlib
import Foundation

/// The Extended Clipboard pseudo-encoding (TigerVNC's, also in libvncserver/x11vnc, QEMU and
/// UltraVNC): UTF-8 clipboard text instead of RFB's Latin-1 cut text.
///
/// It rides on the cut-text messages with a *negative* length. The payload starts with a u32 of
/// flags: format bits (0–15) and one action bit (24–28).
/// - caps: the formats and actions a side supports, plus a u32 size limit per format.
/// - notify: "my clipboard changed and holds these formats" (no data).
/// - request: "send me these formats". peek: "send me a notify".
/// - provide: the data, as a zlib stream of (u32 length + bytes) per format. Each message is
///   its own zlib stream. Text is UTF-8 with CRLF line endings and a terminating NUL.
enum ExtendedClipboard {
    static let pseudoEncoding: Int32 = -1063131698 // 0xC0A1E5CE

    static let text: UInt32 = 1 << 0
    static let caps: UInt32 = 1 << 24
    static let request: UInt32 = 1 << 25
    static let peek: UInt32 = 1 << 26
    static let notify: UInt32 = 1 << 27
    static let provide: UInt32 = 1 << 28
    static let actionMask: UInt32 = 0xFF00_0000
    static let formatMask: UInt32 = 0x0000_FFFF

    /// Largest clipboard text we accept or send.
    static let maxTextSize = 20 << 20

    /// Builds a cut-text message (`type` 6 for the client) carrying an extended payload.
    static func message(type: UInt8, flags: UInt32, payload: [UInt8] = []) -> [UInt8] {
        let length = Int32(-(4 + payload.count))
        return [type, 0, 0, 0] + be32(UInt32(bitPattern: length)) + be32(flags) + payload
    }

    /// Our capabilities: text only, every action.
    static func capsMessage(type: UInt8) -> [UInt8] {
        message(type: type, flags: caps | text | request | peek | notify | provide, payload: be32(UInt32(maxTextSize)))
    }

    static func provideMessage(type: UInt8, text value: String) -> [UInt8] {
        message(type: type, flags: provide | text, payload: encodeProvide(value))
    }

    /// The zlib-compressed provide payload for one text format.
    static func encodeProvide(_ value: String) -> [UInt8] {
        var bytes = Array(value.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n").utf8.prefix(maxTextSize - 1))
        bytes.append(0)
        return deflateSync(be32(UInt32(bytes.count)) + bytes)
    }

    /// Text from a provide payload (after the flags), or nil if it carries none.
    static func decodeProvide(flags: UInt32, payload: [UInt8]) throws -> String? {
        guard flags & text != 0 else { return nil }
        let data = try inflateAll(payload, limit: maxTextSize + 4)
        guard data.count >= 4 else { return nil }
        let length = Int(data[0]) << 24 | Int(data[1]) << 16 | Int(data[2]) << 8 | Int(data[3])
        var bytes = data[4..<min(data.count, 4 + length)]
        while bytes.last == 0 { bytes = bytes.dropLast() }
        return String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// Legacy cut text is Latin-1 by the spec, but several servers send UTF-8. Valid UTF-8 with
    /// non-ASCII bytes is almost never intended Latin-1, so prefer it.
    static func decodeLegacy(_ bytes: [UInt8]) -> String {
        if let utf8 = String(bytes: bytes, encoding: .utf8) { return utf8 }
        return String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }

    // MARK: zlib

    /// One complete-to-sync-flush zlib stream, like TigerVNC's writer.
    static func deflateSync(_ input: [UInt8]) -> [UInt8] {
        var strm = z_stream()
        deflateInit_(&strm, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        defer { deflateEnd(&strm) }
        var inBuf = input
        var out = [UInt8](repeating: 0, count: Int(deflateBound(&strm, uLong(input.count))) + 64)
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

    /// Inflates a whole buffer. Accepts both finished and sync-flushed streams.
    static func inflateAll(_ input: [UInt8], limit: Int) throws -> [UInt8] {
        var strm = z_stream()
        guard inflateInit_(&strm, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw VNCError.protocolError("zlib init failed")
        }
        defer { inflateEnd(&strm) }
        var inBuf = input
        var result: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        let chunkCount = chunk.count
        try inBuf.withUnsafeMutableBufferPointer { i in
            strm.next_in = i.baseAddress; strm.avail_in = uInt(i.count)
            while true {
                let (rc, produced) = chunk.withUnsafeMutableBufferPointer { o -> (Int32, Int) in
                    strm.next_out = o.baseAddress; strm.avail_out = uInt(chunkCount)
                    let rc = inflate(&strm, Z_SYNC_FLUSH)
                    return (rc, chunkCount - Int(strm.avail_out))
                }
                result += chunk.prefix(produced)
                guard result.count <= limit else { throw VNCError.protocolError("Oversized clipboard") }
                if rc == Z_STREAM_END || (rc == Z_BUF_ERROR && produced == 0) { return }
                if rc == Z_OK && strm.avail_in == 0 && produced < chunkCount { return }
                guard rc == Z_OK || rc == Z_BUF_ERROR else { throw VNCError.protocolError("Bad clipboard data") }
            }
        }
        return result
    }
}
