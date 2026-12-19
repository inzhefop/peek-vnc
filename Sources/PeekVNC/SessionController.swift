import AppKit
import PeekCore
import SwiftUI

struct CredentialRequest: Identifiable {
    let id = UUID()
    var needsUsername: Bool
    var message: String?
}

/// One remote session (one window). Owns the `VNCClient` and bridges it to the views.
@MainActor
final class SessionController: ObservableObject, VNCClientDelegate {
    enum Phase: Equatable {
        case idle, connecting, authenticating, connected
        case disconnected(String?)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var desktopName = ""
    @Published private(set) var screenSize: CGSize?
    @Published var credentialRequest: CredentialRequest?
    /// A server key awaiting the user's verdict (trust on first use).
    @Published var identityRequest: ServerIdentity?
    @Published var scaling: ScalingMode
    @Published private(set) var quality: PictureQuality
    /// A short message shown over the session (e.g. "Copied from Pi5"), cleared after a moment.
    @Published private(set) var toast: Toast?

    private(set) var endpoint: Endpoint
    private let store: EndpointStore
    private let keychain: KeychainStore
    private(set) var client: VNCClient?
    private weak var desktopView: RemoteDesktopView?
    private var framebuffer: Framebuffer?
    private var cursor: RemoteCursor?
    /// Password typed this session without "remember"; never persisted.
    private var sessionPassword: String?
    private var lastPasteboardChange = NSPasteboard.general.changeCount
    private var hasFittedWindow = false
    private var toastTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    /// At least one framebuffer update arrived, so a preview won't be a blank screen.
    private var hasPicture = false

    struct Toast: Equatable {
        var systemImage: String
        var text: String
        let id = UUID()
    }

    init(endpoint: Endpoint, store: EndpointStore, keychain: KeychainStore = KeychainStore()) {
        self.endpoint = endpoint
        self.store = store
        self.keychain = keychain
        self.scaling = endpoint.scaling
        self.quality = endpoint.quality
    }

    var statusText: String {
        switch phase {
        case .idle, .connecting: return "Connecting…"
        case .authenticating: return "Authenticating…"
        case .connected:
            if let s = screenSize { return "\(desktopName.isEmpty ? endpoint.address : desktopName) — \(Int(s.width))×\(Int(s.height))" }
            return desktopName
        case .disconnected: return "Disconnected"
        }
    }

    func attach(_ view: RemoteDesktopView) {
        desktopView = view
        view.framebufferView.session = self
        view.framebufferView.setFramebuffer(framebuffer)
        if let cursor { view.framebufferView.setRemoteCursor(cursor) }
    }

    // MARK: Connection

    func connect() {
        client?.delegate = nil
        client?.disconnect()
        if let latest = store.endpoint(endpoint.id) { endpoint = latest }
        let password = sessionPassword ?? keychain.password(for: endpoint.id)
        let config = VNCClient.Configuration(
            host: endpoint.host, port: endpoint.port,
            username: endpoint.username.isEmpty ? nil : endpoint.username,
            password: password, viewOnly: endpoint.viewOnly,
            trustedServerKeys: endpoint.trustedServerKeys, quality: endpoint.quality)
        quality = endpoint.quality
        let c = VNCClient(configuration: config)
        c.delegate = self
        client = c
        phase = .connecting
        c.start()
    }

    func disconnect() {
        if phase == .connected { capturePreview() }
        stopPreviews()
        desktopView?.framebufferView.releaseAllInput()
        client?.disconnect()
    }

    func submitCredentials(username: String, password: String, remember: Bool) {
        credentialRequest = nil
        if username != endpoint.username {
            endpoint.username = username
            store.save(endpoint)
        }
        if remember {
            do {
                try keychain.setPassword(password, for: endpoint.id, label: "Peek VNC: \(endpoint.displayName)")
                sessionPassword = nil
            } catch {
                sessionPassword = password
            }
        } else {
            keychain.deletePassword(for: endpoint.id)
            sessionPassword = password
        }
        connect()
    }

    /// Pins the key (replacing any earlier key of the same kind) and reconnects.
    func trustServerIdentity(_ identity: ServerIdentity) {
        identityRequest = nil
        if let latest = store.endpoint(endpoint.id) { endpoint = latest }
        endpoint.trustedServerKeys.removeAll { $0.hasPrefix(identity.kind.rawValue + ":") }
        endpoint.trustedServerKeys.append(identity.pin)
        store.save(endpoint)
        connect()
    }

    /// Applies immediately to the running session and is remembered for the connection.
    func setQuality(_ newQuality: PictureQuality) {
        quality = newQuality
        endpoint.quality = newQuality
        if var saved = store.endpoint(endpoint.id) {
            saved.quality = newQuality
            store.save(saved)
        }
        client?.setQuality(newQuality)
    }

    func setScaling(_ mode: ScalingMode) {
        scaling = mode
        endpoint.scaling = mode
        if var saved = store.endpoint(endpoint.id) {
            saved.scaling = mode
            store.save(saved)
        }
        if mode == .actualSize { desktopView?.fitWindowToFramebuffer() }
    }

    func sendCtrlAltDel() { desktopView?.framebufferView.sendCtrlAltDel() }
    func refresh() { client?.requestRefresh() }
    func fitWindow() { desktopView?.fitWindowToFramebuffer() }

    var canTypeClipboard: Bool {
        phase == .connected && !endpoint.viewOnly
    }

    /// Types the Mac clipboard on the remote as key presses. Works where clipboard sync doesn't:
    /// login screens, terminals, servers without clipboard support, or text the remote can't
    /// receive as cut text.
    func typeClipboard() {
        guard canTypeClipboard, let client else { return }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            showToast("Clipboard has no text", systemImage: "doc.on.clipboard")
            return
        }
        if text.count > 2000 {
            let alert = NSAlert()
            alert.messageText = "Type \(text.count.formatted()) characters?"
            alert.informativeText = "The clipboard is typed on “\(endpoint.displayName)” key by key, which can take a while."
            alert.addButton(withTitle: "Type")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        // The ⌃⌘ of the shortcut already went to the remote as held modifiers; let go of them first.
        desktopView?.framebufferView.releaseAllInput()
        for event in KeySym.typing(text) { client.sendKey(event.keysym, down: event.down) }
        showToast("Typed \(text.count.formatted()) characters", systemImage: "keyboard")
    }

    func showToast(_ text: String, systemImage: String) {
        toast = Toast(systemImage: systemImage, text: text)
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    /// Offers the Mac clipboard to the remote if it changed since the last time. Called when the
    /// window becomes key and before forwarding shortcut keys, so a paste on the remote always
    /// sees what was copied on the Mac last.
    func pushLocalClipboardIfChanged() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastPasteboardChange else { return }
        lastPasteboardChange = pb.changeCount
        if phase == .connected, let text = pb.string(forType: .string) {
            client?.sendClipboard(text)
        }
    }

    // MARK: VNCClientDelegate

    func vncClient(_ client: VNCClient, didChangePhase phase: VNCClient.Phase) {
        guard client === self.client else { return }
        switch phase {
        case .connecting: self.phase = .connecting
        case .authenticating: self.phase = .authenticating
        case .connected: self.phase = .connected
        }
    }

    func vncClient(_ client: VNCClient, didConnect desktopName: String, framebuffer: Framebuffer) {
        guard client === self.client else { return }
        self.desktopName = desktopName
        store.markConnected(endpoint.id)
        install(framebuffer)
        hasPicture = false
        startPreviews()
        // Give the server our clipboard on connect.
        lastPasteboardChange = -1
        pushLocalClipboardIfChanged()
    }

    func vncClient(_ client: VNCClient, didResize framebuffer: Framebuffer) {
        guard client === self.client else { return }
        install(framebuffer)
    }

    private func install(_ fb: Framebuffer) {
        let sizeChanged = framebuffer.map { $0.width != fb.width || $0.height != fb.height } ?? true
        framebuffer = fb
        screenSize = CGSize(width: fb.width, height: fb.height)
        desktopView?.framebufferView.setFramebuffer(fb)
        desktopView?.needsLayout = true
        if sizeChanged && (!hasFittedWindow || scaling == .actualSize) {
            hasFittedWindow = true
            DispatchQueue.main.async { [weak self] in self?.desktopView?.fitWindowToFramebuffer() }
        }
    }

    func vncClientDidUpdateFramebuffer(_ client: VNCClient) {
        // Presentation is paced by FramebufferView's display link.
        if client === self.client { hasPicture = true }
    }

    // MARK: Screen previews

    /// Snapshots for the connections page: shortly after connecting, then every minute, and once
    /// more when the session ends.
    private func startPreviews() {
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            while !Task.isCancelled {
                self?.capturePreview()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func stopPreviews() {
        previewTask?.cancel()
        previewTask = nil
    }

    private func capturePreview() {
        guard hasPicture, let framebuffer else { return }
        ScreenPreviews.shared.capture(framebuffer, for: endpoint.id)
    }

    func vncClient(_ client: VNCClient, didUpdateCursor cursor: RemoteCursor) {
        guard client === self.client else { return }
        self.cursor = cursor
        desktopView?.framebufferView.setRemoteCursor(cursor)
    }

    func vncClient(_ client: VNCClient, didReceiveClipboard text: String) {
        // Copying *out* is allowed in view-only sessions too: it sends nothing to the remote.
        guard client === self.client, !text.isEmpty else { return }
        let pb = NSPasteboard.general
        guard pb.string(forType: .string) != text else { return }
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastPasteboardChange = pb.changeCount
        showToast("Copied from \(endpoint.displayName)", systemImage: "doc.on.clipboard")
    }

    func vncClient(_ client: VNCClient, didChangeDesktopName name: String) {
        guard client === self.client else { return }
        desktopName = name
    }

    func vncClientDidRingBell(_ client: VNCClient) {
        NSSound.beep()
    }

    func vncClient(_ client: VNCClient, didDisconnectWithError error: Error?) {
        guard client === self.client else { return }
        if phase == .connected { capturePreview() } // the connection dropped; keep its last screen
        stopPreviews()
        desktopView?.framebufferView.releaseAllInput()
        switch error {
        case VNCError.serverIdentityUnverified(let identity)?:
            phase = .disconnected(identity.changed
                ? "The server presented a different key than the one you trusted before. Connecting was stopped."
                : "Waiting for you to verify the server's identity.")
            identityRequest = identity
        case VNCError.credentialsRequired(let needsUsername)?:
            phase = .disconnected(nil)
            credentialRequest = CredentialRequest(needsUsername: needsUsername || !endpoint.username.isEmpty, message: nil)
        case VNCError.authenticationFailed(let reason, let needsUsername)?:
            sessionPassword = nil
            phase = .disconnected(error?.localizedDescription)
            credentialRequest = CredentialRequest(
                needsUsername: needsUsername,
                message: reason.isEmpty ? "The password was not accepted." : reason)
        default:
            phase = .disconnected(error?.localizedDescription)
        }
    }
}
