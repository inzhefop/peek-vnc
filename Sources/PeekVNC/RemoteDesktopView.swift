import AppKit
import PeekCore
import SwiftUI

/// Scroll container around `FramebufferView`: fills the window in fit mode, scrolls in 1:1 mode.
final class RemoteDesktopView: NSView {
    let scrollView = NSScrollView()
    let framebufferView = FramebufferView(frame: .zero)
    private var keyObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?

    var scaling: ScalingMode = .fit {
        didSet {
            framebufferView.scaling = scaling
            needsLayout = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .black
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = framebufferView
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let clip = scrollView.contentSize
        switch scaling {
        case .fit:
            scrollView.hasHorizontalScroller = false
            scrollView.hasVerticalScroller = false
            framebufferView.frame = NSRect(origin: .zero, size: clip)
        case .actualSize:
            scrollView.hasHorizontalScroller = true
            scrollView.hasVerticalScroller = true
            let fb = framebufferView.actualSize
            framebufferView.frame = NSRect(x: 0, y: 0, width: max(clip.width, fb.width), height: max(clip.height, fb.height))
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        [keyObserver, resignObserver].compactMap { $0 }.forEach(NotificationCenter.default.removeObserver)
        keyObserver = nil
        resignObserver = nil
        guard let window else { return }
        window.makeFirstResponder(framebufferView)
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.framebufferView.session?.pushLocalClipboardIfChanged() }
        }
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.framebufferView.releaseAllInput() }
        }
    }

    /// Resizes the window so the remote screen shows 1:1, shrinking to fit the screen if needed.
    func fitWindowToFramebuffer() {
        guard let window, framebufferView.framebuffer != nil, bounds.width > 0,
              !window.styleMask.contains(.fullScreen),
              let screen = window.screen ?? NSScreen.main else { return }
        var content = framebufferView.actualSize
        let chrome = NSSize(width: window.frame.width - bounds.width, height: window.frame.height - bounds.height)
        let visible = screen.visibleFrame
        let maxContent = NSSize(width: visible.width - chrome.width, height: visible.height - chrome.height)
        let shrink = min(1, maxContent.width / content.width, maxContent.height / content.height)
        content = NSSize(width: (content.width * shrink).rounded(), height: (content.height * shrink).rounded())

        let size = NSSize(width: content.width + chrome.width, height: content.height + chrome.height)
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
        window.setFrame(NSRect(origin: origin, size: size), display: true, animate: true)
    }
}

struct RemoteDesktopRepresentable: NSViewRepresentable {
    let controller: SessionController
    let scaling: ScalingMode

    func makeNSView(context: Context) -> RemoteDesktopView {
        let view = RemoteDesktopView(frame: .zero)
        view.scaling = scaling
        controller.attach(view)
        return view
    }

    func updateNSView(_ view: RemoteDesktopView, context: Context) {
        view.scaling = scaling
    }

    static func dismantleNSView(_ view: RemoteDesktopView, coordinator: ()) {
        view.framebufferView.stopDisplayLink()
    }
}
