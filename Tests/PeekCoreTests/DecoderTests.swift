import CZlib
@testable import PeekCore
import XCTest

final class DecoderTests: XCTestCase {
    private let red: [UInt8] = [0x00, 0x00, 0xFF] // cpixel bytes B,G,R
    private let blue: [UInt8] = [0xFF, 0x00, 0x00]
    private let redPx: UInt32 = 0xFFFF_0000
    private let bluePx: UInt32 = 0xFF00_00FF

    private func decodeZRLE(_ data: [UInt8], _ rect: PixelRect, fb: Framebuffer) throws {
        let decoder = try ZRLEDecoder()
        try data.withUnsafeBufferPointer { buf in
            var reader = ByteReader(base: buf.baseAddress!, count: buf.count)
            try decoder.decodeTiles(&reader, into: fb, rect)
            XCTAssertEqual(reader.pos, buf.count, "all tile data consumed")
        }
    }

    func testZRLESolidTile() throws {
        let fb = Framebuffer(width: 4, height: 4)
        try decodeZRLE([1] + red, PixelRect(x: 1, y: 1, width: 2, height: 2), fb: fb)
        XCTAssertEqual(fb.pixel(x: 1, y: 1), redPx)
        XCTAssertEqual(fb.pixel(x: 2, y: 2), redPx)
        XCTAssertEqual(fb.pixel(x: 0, y: 0), Framebuffer.opaque)
        XCTAssertEqual(fb.pixel(x: 3, y: 3), Framebuffer.opaque)
    }

    func testZRLERawTile() throws {
        let fb = Framebuffer(width: 2, height: 1)
        try decodeZRLE([0] + red + blue, PixelRect(x: 0, y: 0, width: 2, height: 1), fb: fb)
        XCTAssertEqual(fb.pixel(x: 0, y: 0), redPx)
        XCTAssertEqual(fb.pixel(x: 1, y: 0), bluePx)
    }

    func testZRLEPackedPaletteRowsAreByteAligned() throws {
        // 3x2 tile, 2-colour palette (1 bit/pixel). Rows: R B R / B B R
        let fb = Framebuffer(width: 3, height: 2)
        try decodeZRLE([2] + red + blue + [0b0100_0000, 0b1100_0000], PixelRect(x: 0, y: 0, width: 3, height: 2), fb: fb)
        XCTAssertEqual([fb.pixel(x: 0, y: 0), fb.pixel(x: 1, y: 0), fb.pixel(x: 2, y: 0)], [redPx, bluePx, redPx])
        XCTAssertEqual([fb.pixel(x: 0, y: 1), fb.pixel(x: 1, y: 1), fb.pixel(x: 2, y: 1)], [bluePx, bluePx, redPx])
    }

    func testZRLEPlainRLESpansRows() throws {
        // 3x2 tile: red run of 4 (crosses the row), then blue run of 2.
        let fb = Framebuffer(width: 3, height: 2)
        try decodeZRLE([128] + red + [3] + blue + [1], PixelRect(x: 0, y: 0, width: 3, height: 2), fb: fb)
        XCTAssertEqual(fb.pixel(x: 0, y: 1), redPx)
        XCTAssertEqual(fb.pixel(x: 1, y: 1), bluePx)
        XCTAssertEqual(fb.pixel(x: 2, y: 1), bluePx)
    }

    func testZRLELongRunLength() throws {
        // 64x64 tile = 4096 pixels: run length 1 + 255*16 + 15 = 4096
        let fb = Framebuffer(width: 64, height: 64)
        try decodeZRLE([128] + blue + [UInt8](repeating: 255, count: 16) + [15], PixelRect(x: 0, y: 0, width: 64, height: 64), fb: fb)
        XCTAssertEqual(fb.pixel(x: 63, y: 63), bluePx)
    }

    func testZRLEPaletteRLE() throws {
        // palette [red, blue]; index 1 with run (128|1, len 3 → 4), then single index 0, single 0
        let fb = Framebuffer(width: 3, height: 2)
        try decodeZRLE([130] + red + blue + [0x81, 3, 0, 0], PixelRect(x: 0, y: 0, width: 3, height: 2), fb: fb)
        XCTAssertEqual(fb.pixel(x: 0, y: 1), bluePx)
        XCTAssertEqual(fb.pixel(x: 1, y: 1), redPx)
    }

    func testZRLEMultipleTiles() throws {
        // 70x1 rect → two tiles (64 + 6)
        let fb = Framebuffer(width: 70, height: 1)
        try decodeZRLE([1] + red + [1] + blue, PixelRect(x: 0, y: 0, width: 70, height: 1), fb: fb)
        XCTAssertEqual(fb.pixel(x: 63, y: 0), redPx)
        XCTAssertEqual(fb.pixel(x: 64, y: 0), bluePx)
    }

    func testZRLERejectsRunOverflow() throws {
        let fb = Framebuffer(width: 2, height: 1)
        XCTAssertThrowsError(try decodeZRLE([128] + red + [5], PixelRect(x: 0, y: 0, width: 2, height: 1), fb: fb))
    }

    func testZRLETruncatedDataThrows() throws {
        let fb = Framebuffer(width: 2, height: 1)
        XCTAssertThrowsError(try decodeZRLE([0] + red, PixelRect(x: 0, y: 0, width: 2, height: 1), fb: fb))
    }

    func testInflaterKeepsStreamAcrossFeeds() throws {
        let inflater = try Inflater()
        let payloads: [[UInt8]] = [Array("hello ".utf8), Array(repeating: 0x42, count: 300_000)]
        var strm = z_stream()
        XCTAssertEqual(deflateInit_(&strm, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)), Z_OK)
        defer { deflateEnd(&strm) }
        for payload in payloads {
            var input = payload
            var out = [UInt8](repeating: 0, count: payload.count + 1024)
            let outCount = out.count
            input.withUnsafeMutableBufferPointer { inBuf in
                out.withUnsafeMutableBufferPointer { outBuf in
                    strm.next_in = inBuf.baseAddress
                    strm.avail_in = uInt(inBuf.count)
                    strm.next_out = outBuf.baseAddress
                    strm.avail_out = uInt(outCount)
                    XCTAssertEqual(deflate(&strm, Z_SYNC_FLUSH), Z_OK)
                }
            }
            let compressed = Array(out.prefix(outCount - Int(strm.avail_out)))
            inflater.resetOutput()
            try compressed.withUnsafeBytes { try inflater.feed($0.baseAddress!, compressed.count) }
            XCTAssertEqual(Array(UnsafeBufferPointer(start: inflater.output, count: inflater.count)), payload)
        }
    }

    func testFramebufferCopyOverlapping() {
        let fb = Framebuffer(width: 4, height: 4)
        for y in 0..<4 { for x in 0..<4 { fb.row(y)[x] = UInt32(y * 4 + x) } }
        fb.copy(fromX: 0, fromY: 0, toX: 1, toY: 1, width: 3, height: 3)
        XCTAssertEqual(fb.pixel(x: 1, y: 1), 0)
        XCTAssertEqual(fb.pixel(x: 3, y: 3), 10)
        XCTAssertEqual(fb.pixel(x: 2, y: 3), 9)
    }

    func testFramebufferFillClips() {
        let fb = Framebuffer(width: 2, height: 2)
        fb.fill(x: 1, y: 1, width: 10, height: 10, color: 5)
        XCTAssertEqual(fb.pixel(x: 1, y: 1), 5)
        XCTAssertEqual(fb.pixel(x: 0, y: 0), Framebuffer.opaque)
    }

    func testDirtyRectAccumulates() {
        let fb = Framebuffer(width: 100, height: 100)
        _ = fb.takeDirtyRect() // initial full-screen dirty
        XCTAssertNil(fb.takeDirtyRect())
        fb.markDirty(PixelRect(x: 10, y: 10, width: 5, height: 5))
        fb.markDirty(PixelRect(x: 50, y: 2, width: 1, height: 1))
        XCTAssertEqual(fb.takeDirtyRect(), PixelRect(x: 10, y: 2, width: 41, height: 13))
    }
}
