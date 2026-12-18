// Renders the app icon. Usage: swift scripts/make-icon.swift <output.icns>
import AppKit

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    // Squircle-ish background with the standard macOS icon inset.
    let inset = s * 0.1
    let bg = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset),
                          xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(colors: [NSColor(red: 0.20, green: 0.45, blue: 0.98, alpha: 1),
                        NSColor(red: 0.42, green: 0.22, blue: 0.86, alpha: 1)])!.draw(in: bg, angle: -60)
    // Screen.
    let screen = NSRect(x: s * 0.24, y: s * 0.36, width: s * 0.52, height: s * 0.36)
    NSColor.white.withAlphaComponent(0.95).setFill()
    NSBezierPath(roundedRect: screen, xRadius: s * 0.04, yRadius: s * 0.04).fill()
    NSColor(red: 0.10, green: 0.14, blue: 0.30, alpha: 1).setFill()
    NSBezierPath(roundedRect: screen.insetBy(dx: s * 0.025, dy: s * 0.025), xRadius: s * 0.02, yRadius: s * 0.02).fill()
    // Stand.
    NSColor.white.withAlphaComponent(0.95).setFill()
    NSBezierPath(rect: NSRect(x: s * 0.46, y: s * 0.29, width: s * 0.08, height: s * 0.07)).fill()
    NSBezierPath(roundedRect: NSRect(x: s * 0.36, y: s * 0.26, width: s * 0.28, height: s * 0.04),
                 xRadius: s * 0.02, yRadius: s * 0.02).fill()
    // Eye on the screen ("peek").
    let eye = NSBezierPath()
    let cx = screen.midX, cy = screen.midY, w = s * 0.17, h = s * 0.09
    eye.move(to: NSPoint(x: cx - w, y: cy))
    eye.curve(to: NSPoint(x: cx + w, y: cy), controlPoint1: NSPoint(x: cx - w / 2, y: cy + h), controlPoint2: NSPoint(x: cx + w / 2, y: cy + h))
    eye.curve(to: NSPoint(x: cx - w, y: cy), controlPoint1: NSPoint(x: cx + w / 2, y: cy - h), controlPoint2: NSPoint(x: cx - w / 2, y: cy - h))
    NSColor.white.setFill()
    eye.fill()
    NSColor(red: 0.20, green: 0.45, blue: 0.98, alpha: 1).setFill()
    let r = s * 0.045
    NSBezierPath(ovalIn: NSRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r)).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try task.run()
task.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
exit(task.terminationStatus)
