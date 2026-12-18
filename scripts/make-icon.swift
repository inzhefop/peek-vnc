// Renders the app icon.
//   swift scripts/make-icon.swift <output.icns>    build the .icns
//   swift scripts/make-icon.swift <output.png>     1024px preview
import AppKit
import CoreGraphics

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: rgb, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255,
                                          CGFloat(hex & 0xFF) / 255, alpha])!
}

func gradient(_ stops: [(UInt32, CGFloat, CGFloat)]) -> CGGradient {
    CGGradient(colorsSpace: rgb, colors: stops.map { color($0.0, $0.1) } as CFArray, locations: stops.map { $0.2 })!
}

/// Apple-style continuous-corner squircle (superellipse, n = 5).
func squircle(_ rect: CGRect, exponent n: CGFloat = 5) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = rect.midX + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
        let y = rect.midY + b * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
        i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
    }
    path.closeSubpath()
    return path
}

func roundedRect(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func eyePath(center c: CGPoint, halfWidth w: CGFloat, halfHeight h: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: c.x - w, y: c.y))
    p.addCurve(to: CGPoint(x: c.x + w, y: c.y), control1: CGPoint(x: c.x - w * 0.45, y: c.y + h * 1.32),
               control2: CGPoint(x: c.x + w * 0.45, y: c.y + h * 1.32))
    p.addCurve(to: CGPoint(x: c.x - w, y: c.y), control1: CGPoint(x: c.x + w * 0.45, y: c.y - h * 1.32),
               control2: CGPoint(x: c.x - w * 0.45, y: c.y - h * 1.32))
    p.closeSubpath()
    return p
}

/// Draws the icon in a 1024×1024 coordinate space (origin bottom-left).
func draw(_ ctx: CGContext) {
    // Icon grid: 824pt body centred on a 1024 canvas, with room for the drop shadow.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = squircle(body)

    // Drop shadow under the whole tile.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.35))
    ctx.addPath(shape); ctx.setFillColor(color(0x1B1F5E)); ctx.fillPath()
    ctx.restoreGState()

    // Background: deep indigo → violet with a cyan glow from the top-left.
    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    ctx.drawLinearGradient(gradient([(0x2A6BF2, 1, 0), (0x4433C9, 1, 0.55), (0x2A1660, 1, 1)]),
                           start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])
    ctx.drawRadialGradient(gradient([(0x5EE7FF, 0.55, 0), (0x5EE7FF, 0, 1)]),
                           startCenter: CGPoint(x: 260, y: 860), startRadius: 0,
                           endCenter: CGPoint(x: 260, y: 860), endRadius: 560, options: [])
    // Soft top sheen.
    ctx.drawLinearGradient(gradient([(0xFFFFFF, 0.16, 0), (0xFFFFFF, 0, 1)]),
                           start: CGPoint(x: 512, y: body.maxY), end: CGPoint(x: 512, y: 560), options: [])
    ctx.restoreGState()

    // Hairline inner border for definition on dark backgrounds.
    ctx.saveGState()
    ctx.addPath(squircle(body.insetBy(dx: 1.5, dy: 1.5)))
    ctx.setStrokeColor(color(0xFFFFFF, 0.18)); ctx.setLineWidth(3); ctx.strokePath()
    ctx.restoreGState()

    // Monitor geometry.
    let bezel = CGRect(x: 214, y: 348, width: 596, height: 420)
    let screen = bezel.insetBy(dx: 26, dy: 26)

    // Stand: neck + foot, drawn behind the bezel.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x0A0830, 0.45))
    let neck = CGMutablePath()
    neck.move(to: CGPoint(x: 462, y: 352)); neck.addLine(to: CGPoint(x: 562, y: 352))
    neck.addLine(to: CGPoint(x: 584, y: 268)); neck.addLine(to: CGPoint(x: 440, y: 268)); neck.closeSubpath()
    ctx.addPath(neck); ctx.addPath(roundedRect(CGRect(x: 356, y: 240, width: 312, height: 40), 20))
    ctx.setFillColor(color(0xDCE1F2)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(neck); ctx.addPath(roundedRect(CGRect(x: 356, y: 240, width: 312, height: 40), 20)); ctx.clip()
    ctx.drawLinearGradient(gradient([(0xFFFFFF, 1, 0), (0xB8C0DE, 1, 1)]),
                           start: CGPoint(x: 512, y: 352), end: CGPoint(x: 512, y: 240), options: [])
    ctx.restoreGState()

    // Bezel with shadow and a brushed-white gradient.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 40, color: color(0x0A0830, 0.55))
    ctx.addPath(roundedRect(bezel, 52)); ctx.setFillColor(color(0xF2F4FB)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(roundedRect(bezel, 52)); ctx.clip()
    ctx.drawLinearGradient(gradient([(0xFFFFFF, 1, 0), (0xD9DEF0, 1, 1)]),
                           start: CGPoint(x: 512, y: bezel.maxY), end: CGPoint(x: 512, y: bezel.minY), options: [])
    ctx.restoreGState()

    // Screen: deep night-blue with a subtle vignette.
    ctx.saveGState()
    ctx.addPath(roundedRect(screen, 30)); ctx.clip()
    ctx.drawLinearGradient(gradient([(0x1B2C7A, 1, 0), (0x0B1033, 1, 1)]),
                           start: CGPoint(x: screen.minX, y: screen.maxY), end: CGPoint(x: screen.maxX, y: screen.minY), options: [])
    let eyeCenter = CGPoint(x: screen.midX, y: screen.midY - 4)
    ctx.drawRadialGradient(gradient([(0x3E8BFF, 0.55, 0), (0x3E8BFF, 0, 1)]),
                           startCenter: eyeCenter, startRadius: 0, endCenter: eyeCenter, endRadius: 250, options: [])

    // The eye: white sclera, layered iris, pupil, catch-light.
    let eye = eyePath(center: eyeCenter, halfWidth: 190, halfHeight: 92)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 30, color: color(0x7FD8FF, 0.65))
    ctx.addPath(eye); ctx.setFillColor(color(0xFFFFFF)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(eye); ctx.clip()
    ctx.drawLinearGradient(gradient([(0xFFFFFF, 1, 0), (0xDCE6FA, 1, 1)]),
                           start: CGPoint(x: eyeCenter.x, y: eyeCenter.y + 100), end: CGPoint(x: eyeCenter.x, y: eyeCenter.y - 100), options: [])
    let irisRadius: CGFloat = 84
    ctx.drawRadialGradient(gradient([(0x7FF0FF, 1, 0), (0x2E9BFF, 1, 0.55), (0x2140C8, 1, 0.92), (0x16206B, 1, 1)]),
                           startCenter: eyeCenter, startRadius: 0, endCenter: eyeCenter, endRadius: irisRadius, options: [])
    ctx.addEllipse(in: CGRect(x: eyeCenter.x - 38, y: eyeCenter.y - 38, width: 76, height: 76))
    ctx.setFillColor(color(0x070B24)); ctx.fillPath()
    ctx.addEllipse(in: CGRect(x: eyeCenter.x + 10, y: eyeCenter.y + 14, width: 30, height: 30))
    ctx.setFillColor(color(0xFFFFFF, 0.95)); ctx.fillPath()
    ctx.addEllipse(in: CGRect(x: eyeCenter.x - 30, y: eyeCenter.y - 34, width: 12, height: 12))
    ctx.setFillColor(color(0xFFFFFF, 0.55)); ctx.fillPath()
    ctx.restoreGState()

    // Glass reflection sweeping across the screen.
    let glare = CGMutablePath()
    glare.move(to: CGPoint(x: screen.minX, y: screen.maxY))
    glare.addLine(to: CGPoint(x: screen.minX + 300, y: screen.maxY))
    glare.addLine(to: CGPoint(x: screen.minX + 120, y: screen.minY))
    glare.addLine(to: CGPoint(x: screen.minX, y: screen.minY))
    glare.closeSubpath()
    ctx.addPath(glare); ctx.clip()
    ctx.drawLinearGradient(gradient([(0xFFFFFF, 0.13, 0), (0xFFFFFF, 0.0, 1)]),
                           start: CGPoint(x: screen.minX, y: screen.maxY), end: CGPoint(x: screen.minX + 260, y: screen.minY), options: [])
    ctx.restoreGState()
}

func render(_ px: Int) -> Data {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    ctx.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    draw(ctx)
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
if output.pathExtension == "png" {
    try render(1024).write(to: output)
    exit(0)
}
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
