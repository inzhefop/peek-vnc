import Foundation

/// A rectangle in framebuffer pixel coordinates (origin top-left).
public struct PixelRect: Equatable, Sendable {
    public var x: Int, y: Int, width: Int, height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public var maxX: Int { x + width }
    public var maxY: Int { y + height }

    public func union(_ other: PixelRect) -> PixelRect {
        if isEmpty { return other }
        if other.isEmpty { return self }
        let nx = min(x, other.x), ny = min(y, other.y)
        return PixelRect(x: nx, y: ny, width: max(maxX, other.maxX) - nx, height: max(maxY, other.maxY) - ny)
    }
}

/// The remote screen in client memory.
///
/// Pixels are 32-bit little-endian `0xAARRGGBB` (bytes B,G,R,A in memory), i.e. the
/// layout of `kCVPixelFormatType_32BGRA`, with alpha always forced to 0xFF. The client
/// negotiates a matching RFB pixel format, so decoders write server pixels nearly verbatim.
///
/// Decoders write from the network thread; the UI copies out of it on the main thread
/// (see `takeDirtyRect`). Torn reads are possible and harmless; memory is never freed
/// while the object is alive.
public final class Framebuffer: @unchecked Sendable {
    public static let opaque: UInt32 = 0xFF00_0000

    public let width: Int
    public let height: Int
    public let pixels: UnsafeMutablePointer<UInt32>

    private let dirtyLock = NSLock()
    private var dirty = PixelRect(x: 0, y: 0, width: 0, height: 0)

    public init(width: Int, height: Int) {
        self.width = max(width, 1)
        self.height = max(height, 1)
        pixels = .allocate(capacity: self.width * self.height)
        pixels.initialize(repeating: Framebuffer.opaque, count: self.width * self.height)
        dirty = PixelRect(x: 0, y: 0, width: self.width, height: self.height)
    }

    deinit {
        pixels.deallocate()
    }

    public var bytesPerRow: Int { width * 4 }

    @inline(__always)
    public func row(_ y: Int) -> UnsafeMutablePointer<UInt32> {
        pixels + y * width
    }

    public func pixel(x: Int, y: Int) -> UInt32 {
        pixels[y * width + x]
    }

    public func contains(_ r: PixelRect) -> Bool {
        r.x >= 0 && r.y >= 0 && r.width >= 0 && r.height >= 0 && r.maxX <= width && r.maxY <= height
    }

    /// Fills a rectangle, clipped to the framebuffer bounds.
    public func fill(x: Int, y: Int, width w: Int, height h: Int, color: UInt32) {
        let x0 = max(x, 0), y0 = max(y, 0)
        let x1 = min(x + w, width), y1 = min(y + h, height)
        guard x1 > x0, y1 > y0 else { return }
        let n = x1 - x0
        for yy in y0..<y1 {
            (row(yy) + x0).update(repeating: color, count: n)
        }
    }

    /// CopyRect: source and destination may overlap. Caller validates bounds.
    public func copy(fromX sx: Int, fromY sy: Int, toX dx: Int, toY dy: Int, width w: Int, height h: Int) {
        guard w > 0, h > 0 else { return }
        let bytes = w * 4
        if sy < dy {
            for i in stride(from: h - 1, through: 0, by: -1) {
                memmove(row(dy + i) + dx, row(sy + i) + sx, bytes)
            }
        } else {
            for i in 0..<h {
                memmove(row(dy + i) + dx, row(sy + i) + sx, bytes)
            }
        }
    }

    public func markDirty(_ r: PixelRect) {
        dirtyLock.lock()
        dirty = dirty.union(r)
        dirtyLock.unlock()
    }

    /// Returns and clears the region changed since the last call (nil if nothing changed).
    public func takeDirtyRect() -> PixelRect? {
        dirtyLock.lock()
        defer { dirtyLock.unlock() }
        guard !dirty.isEmpty else { return nil }
        let r = dirty
        dirty = PixelRect(x: 0, y: 0, width: 0, height: 0)
        return r
    }
}
