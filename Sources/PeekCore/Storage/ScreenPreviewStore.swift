import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Small JPEG snapshots of each connection's remote screen, one file per endpoint id, shown on
/// the connections page. They stay on this Mac, in Application Support.
public struct ScreenPreviewStore: Sendable {
    public let directory: URL
    /// Longest edge of a saved preview, in pixels.
    public var maxDimension = 1280

    public init(directory: URL) {
        self.directory = directory
    }

    public static func standard() -> ScreenPreviewStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ScreenPreviewStore(directory: base.appendingPathComponent("Peek VNC/Previews", isDirectory: true))
    }

    public func url(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).jpg")
    }

    /// Downscales and writes the framebuffer. Reads it without locking: a torn frame is fine for
    /// a thumbnail. Keep a reference to `framebuffer` for the duration (its memory is freed on deinit).
    public func save(_ framebuffer: Framebuffer, for id: UUID) throws {
        let scale = min(1, Double(maxDimension) / Double(max(framebuffer.width, framebuffer.height)))
        let width = max(1, Int((Double(framebuffer.width) * scale).rounded()))
        let height = max(1, Int((Double(framebuffer.height) * scale).rounded()))
        // Framebuffer pixels are BGRA in memory = 32-bit little-endian with alpha first (opaque).
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(dataInfo: nil, data: framebuffer.pixels,
                                            size: framebuffer.bytesPerRow * framebuffer.height,
                                            releaseData: { _, _, _ in }),
              let source = CGImage(width: framebuffer.width, height: framebuffer.height, bitsPerComponent: 8,
                                   bitsPerPixel: 32, bytesPerRow: framebuffer.bytesPerRow, space: space,
                                   bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider,
                                   decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: info)
        else { throw CocoaError(.fileWriteUnknown) }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tmp = directory.appendingPathComponent(".\(id.uuidString).tmp")
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        _ = try FileManager.default.replaceItemAt(url(for: id), withItemAt: tmp)
    }

    public func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(for: id))
    }

    public func deleteAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}
