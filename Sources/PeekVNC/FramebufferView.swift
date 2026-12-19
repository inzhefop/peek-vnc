import AppKit
import IOSurface
import PeekCore
import QuartzCore

/// Draws the remote framebuffer and turns local mouse/keyboard events into RFB input.
///
/// Rendering: the decoder writes into `Framebuffer` (plain memory) on the network thread.
/// A display link (vsync, up to 120 Hz on ProMotion) checks for changes on every screen
/// refresh, copies the changed region into one of two IOSurfaces and makes that surface the
/// layer's contents. Swapping surfaces (rather than mutating the visible
/// one) is what makes Core Animation pick up the new pixels without private API.
final class FramebufferView: NSView {
    weak var session: SessionController?

    var scaling: ScalingMode = .fit {
        didSet { if oldValue != scaling { needsLayout = true; updateFilters() } }
    }

    private(set) var framebuffer: Framebuffer?
    private let contentLayer = CALayer()
    private var surfaces: [IOSurface] = []
    private var surfaceIndex = 0
    /// Region changed since the *other* surface was last written (it missed that frame).
    private var pendingForNext: PixelRect?

    private var remoteCursor: RemoteCursor?
    private var nsCursor: NSCursor?
    private var buttonMask: UInt8 = 0
    private var pressedKeys: [UInt16: UInt32] = [:]
    private var scrollX: CGFloat = 0
    private var scrollY: CGFloat = 0
    private var frameLink: CADisplayLink?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        contentLayer.contentsGravity = .resize
        contentLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        layer?.addSublayer(contentLayer)
        updateFilters()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    // MARK: Framebuffer & display

    func setFramebuffer(_ fb: Framebuffer?) {
        framebuffer = fb
        surfaces = []
        pendingForNext = nil
        if let fb {
            surfaces = (0..<2).compactMap { _ in Self.makeSurface(width: fb.width, height: fb.height) }
            fb.markDirty(PixelRect(x: 0, y: 0, width: fb.width, height: fb.height))
        }
        contentLayer.contents = nil
        needsLayout = true
        invalidateIntrinsicContentSize()
        present()
    }

    private static func makeSurface(width: Int, height: Int) -> IOSurface? {
        IOSurface(properties: [
            .width: width,
            .height: height,
            .bytesPerElement: 4,
            .pixelFormat: UInt32(0x4247_5241), // 'BGRA'
        ])
    }

    /// Pushes changed pixels to the screen. Called (coalesced) after each framebuffer update.
    func present() {
        guard let fb = framebuffer, surfaces.count == 2 else { return }
        let dirty = fb.takeDirtyRect()
        guard dirty != nil || pendingForNext != nil else { return }

        let region = (dirty ?? PixelRect(x: 0, y: 0, width: 0, height: 0))
            .union(pendingForNext ?? PixelRect(x: 0, y: 0, width: 0, height: 0))
        surfaceIndex ^= 1
        let surface = surfaces[surfaceIndex]
        surface.lock(options: [], seed: nil)
        let dst = surface.baseAddress
        let dstStride = surface.bytesPerRow
        let rowBytes = region.width * 4
        for y in region.y..<region.maxY {
            memcpy(dst + y * dstStride + region.x * 4, fb.row(y) + region.x, rowBytes)
        }
        surface.unlock(options: [], seed: nil)
        pendingForNext = dirty

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.contents = surface
        CATransaction.commit()
    }

    // MARK: Layout

    /// Size of the framebuffer in points when shown 1:1 (one remote pixel per device pixel).
    var actualSize: NSSize {
        guard let fb = framebuffer else { return .zero }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        return NSSize(width: CGFloat(fb.width) / scale, height: CGFloat(fb.height) / scale)
    }

    /// Where the framebuffer is drawn, in view coordinates.
    var displayRect: CGRect {
        guard let fb = framebuffer, bounds.width > 0, bounds.height > 0 else { return bounds }
        let size: CGSize
        switch scaling {
        case .fit:
            let s = min(bounds.width / CGFloat(fb.width), bounds.height / CGFloat(fb.height))
            size = CGSize(width: CGFloat(fb.width) * s, height: CGFloat(fb.height) * s)
        case .actualSize:
            size = actualSize
        }
        let rect = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                          width: size.width, height: size.height)
        return backingAlignedRect(rect, options: .alignAllEdgesNearest)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.frame = displayRect
        CATransaction.commit()
        updateFilters()
        rebuildCursor()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopDisplayLink()
        guard window != nil else { return }
        let link = displayLink(target: self, selector: #selector(displayTick(_:)))
        link.add(to: .main, forMode: .common) // keeps updating during live resize and menu tracking
        frameLink = link
    }

    func stopDisplayLink() {
        frameLink?.invalidate()
        frameLink = nil
    }

    @objc private func displayTick(_ link: CADisplayLink) {
        present()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    private func updateFilters() {
        // Device pixels per remote pixel. At exact integer scales (1:1, or 2× on Retina) nearest-
        // neighbour is pixel-perfect and keeps text crisp; anything else needs smoothing.
        var crisp = scaling == .actualSize
        if let fb = framebuffer, !crisp {
            let scale = displayRect.width * (window?.backingScaleFactor ?? 2) / CGFloat(fb.width)
            crisp = scale >= 1 && abs(scale - scale.rounded()) < 0.01
        }
        contentLayer.magnificationFilter = crisp ? .nearest : .linear
        contentLayer.minificationFilter = crisp ? .nearest : .linear
    }

    // MARK: Cursor

    func setRemoteCursor(_ cursor: RemoteCursor) {
        remoteCursor = cursor
        rebuildCursor()
    }

    private func rebuildCursor() {
        guard let c = remoteCursor, let fb = framebuffer else { nsCursor = nil; return }
        let scale = displayRect.width / CGFloat(fb.width) // points per remote pixel
        if c.width == 0 || c.height == 0 {
            nsCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
        } else if let provider = CGDataProvider(data: Data(c.rgba) as CFData),
                  let cg = CGImage(width: c.width, height: c.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: c.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            let size = NSSize(width: max(CGFloat(c.width) * scale, 1), height: max(CGFloat(c.height) * scale, 1))
            nsCursor = NSCursor(image: NSImage(cgImage: cg, size: size),
                                hotSpot: NSPoint(x: CGFloat(c.hotspotX) * scale, y: CGFloat(c.hotspotY) * scale))
        }
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: nsCursor ?? .arrow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    override func cursorUpdate(with event: NSEvent) {
        (nsCursor ?? .arrow).set()
    }

    // MARK: Mouse

    private func remotePoint(_ event: NSEvent) -> (Int, Int)? {
        guard let fb = framebuffer else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let r = displayRect
        guard r.width > 0, r.height > 0 else { return nil }
        let x = (p.x - r.minX) / r.width * CGFloat(fb.width)
        let y = (r.maxY - p.y) / r.height * CGFloat(fb.height)
        return (min(max(Int(x), 0), fb.width - 1), min(max(Int(y), 0), fb.height - 1))
    }

    private func sendPointer(_ event: NSEvent, buttons: UInt8? = nil) {
        guard let (x, y) = remotePoint(event) else { return }
        session?.client?.sendPointer(x: x, y: y, buttons: buttons ?? buttonMask)
    }

    private func button(_ event: NSEvent) -> UInt8 {
        switch event.buttonNumber {
        case 0: return VNCClient.buttonLeft
        case 1: return VNCClient.buttonRight
        case 2: return VNCClient.buttonMiddle
        default: return 0
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        buttonMask |= button(event); sendPointer(event)
    }
    override func mouseUp(with event: NSEvent) { buttonMask &= ~button(event); sendPointer(event) }
    override func rightMouseDown(with event: NSEvent) { buttonMask |= button(event); sendPointer(event) }
    override func rightMouseUp(with event: NSEvent) { buttonMask &= ~button(event); sendPointer(event) }
    override func otherMouseDown(with event: NSEvent) { buttonMask |= button(event); sendPointer(event) }
    override func otherMouseUp(with event: NSEvent) { buttonMask &= ~button(event); sendPointer(event) }
    override func mouseMoved(with event: NSEvent) { sendPointer(event) }
    override func mouseDragged(with event: NSEvent) { sendPointer(event) }
    override func rightMouseDragged(with event: NSEvent) { sendPointer(event) }
    override func otherMouseDragged(with event: NSEvent) { sendPointer(event) }

    override func scrollWheel(with event: NSEvent) {
        // ⌥-scroll pans the local view in 1:1 mode; everything else scrolls the remote.
        if scaling == .actualSize, event.modifierFlags.contains(.option) {
            super.scrollWheel(with: event)
            return
        }
        if event.phase == .began { scrollX = 0; scrollY = 0 }
        let divisor: CGFloat = event.hasPreciseScrollingDeltas ? 12 : 1
        scrollY += event.scrollingDeltaY / divisor
        scrollX += event.scrollingDeltaX / divisor

        func clicks(_ accum: inout CGFloat, positive: UInt8, negative: UInt8) {
            while abs(accum) >= 1 {
                let bit = accum > 0 ? positive : negative
                sendPointer(event, buttons: buttonMask | bit)
                sendPointer(event, buttons: buttonMask)
                accum -= accum > 0 ? 1 : -1
            }
        }
        clicks(&scrollY, positive: VNCClient.wheelUp, negative: VNCClient.wheelDown)
        clicks(&scrollX, positive: VNCClient.wheelLeft, negative: VNCClient.wheelRight)
    }

    // MARK: Keyboard

    private var commandMapping: CommandKeyMapping {
        CommandKeyMapping(rawValue: UserDefaults.standard.string(forKey: Preferences.commandKey) ?? "") ?? .superKey
    }

    private func keysym(for event: NSEvent) -> UInt32? {
        if let sym = KeySym.special(keyCode: event.keyCode) { return sym }
        guard let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first else { return nil }
        return KeySym.character(scalar)
    }

    override func keyDown(with event: NSEvent) {
        // Ctrl+V, Ctrl+Shift+V, Shift+Insert: make sure the remote has the latest Mac clipboard.
        if !event.modifierFlags.intersection([.control, .command]).isEmpty || event.keyCode == 114 {
            session?.pushLocalClipboardIfChanged()
        }
        guard let sym = keysym(for: event) else { return }
        pressedKeys[event.keyCode] = sym
        session?.client?.sendKey(sym, down: true)
    }

    override func keyUp(with event: NSEvent) {
        guard let sym = pressedKeys.removeValue(forKey: event.keyCode) ?? keysym(for: event) else { return }
        session?.client?.sendKey(sym, down: false)
    }

    /// ⌘-shortcuts arrive here instead of keyDown. Forward them unless they are ones the
    /// app must keep (quit, hide, window cycling, any ⌃⌘ combination), or forwarding is off.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown,
              event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        let forward = UserDefaults.standard.object(forKey: Preferences.forwardShortcuts) as? Bool ?? true
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let reserved = (flags == .command && ["q", "h", "`"].contains(chars))
            || flags == [.command, .control] // ⌃⌘ shortcuts drive the Connection menu
        if !forward || reserved { return super.performKeyEquivalent(with: event) }

        // AppKit doesn't reliably deliver keyUp for ⌘-combinations, so send press and release now.
        guard let sym = keysym(for: event) else { return true }
        session?.pushLocalClipboardIfChanged() // ⌘V on a Mac server pastes what was copied here
        session?.client?.sendKey(sym, down: true)
        session?.client?.sendKey(sym, down: false)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        let code = event.keyCode
        guard let sym = KeySym.modifier(keyCode: code, command: commandMapping) else { return }
        if code == 57 { // Caps Lock reports state, not press/release
            session?.client?.sendKey(sym, down: true)
            session?.client?.sendKey(sym, down: false)
            return
        }
        let flag: NSEvent.ModifierFlags = switch code {
        case 56, 60: .shift
        case 59, 62: .control
        case 58, 61: .option
        default: .command
        }
        if pressedKeys[code] != nil || !event.modifierFlags.contains(flag) {
            if let down = pressedKeys.removeValue(forKey: code) { session?.client?.sendKey(down, down: false) }
        } else {
            pressedKeys[code] = sym
            session?.client?.sendKey(sym, down: true)
        }
    }

    /// Releases everything we told the server is held, e.g. when focus leaves the view,
    /// so the remote doesn't end up with a stuck modifier.
    func releaseAllInput() {
        for sym in pressedKeys.values { session?.client?.sendKey(sym, down: false) }
        pressedKeys.removeAll()
        if buttonMask != 0, let window, framebuffer != nil {
            buttonMask = 0
            let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if let event = NSEvent.mouseEvent(with: .mouseMoved, location: convert(p, to: nil), modifierFlags: [],
                                              timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                              eventNumber: 0, clickCount: 0, pressure: 0) {
                sendPointer(event)
            }
        }
    }

    override func resignFirstResponder() -> Bool {
        releaseAllInput()
        return super.resignFirstResponder()
    }

    func sendCtrlAltDel() {
        guard let client = session?.client else { return }
        for sym in [KeySym.controlL, KeySym.altL, KeySym.delete] { client.sendKey(sym, down: true) }
        for sym in [KeySym.delete, KeySym.altL, KeySym.controlL] { client.sendKey(sym, down: false) }
    }
}
