import Foundation

public enum VNCError: LocalizedError, Equatable {
    case unsupportedVersion(String)
    case serverRefused(String)
    case noSupportedSecurityType([UInt8])
    case unsupportedSubtypes(String)
    /// The server's key isn't trusted yet (or changed). Trust it and reconnect to continue.
    case serverIdentityUnverified(ServerIdentity)
    /// The server needs credentials we don't have. `needsUsername` is true for macOS (ARD) auth.
    case credentialsRequired(needsUsername: Bool)
    case authenticationFailed(reason: String, needsUsername: Bool)
    case protocolError(String)
    case unsupportedEncoding(Int32)
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let v): return "Unsupported server protocol version “\(v)”."
        case .serverRefused(let reason): return "The server refused the connection: \(reason)"
        case .noSupportedSecurityType(let types):
            let names = types.map { VNCClient.SecurityType.name(of: $0) }.joined(separator: ", ")
            return "The server only offers authentication methods Peek VNC doesn't support: \(names)."
        case .unsupportedSubtypes(let msg): return msg
        case .serverIdentityUnverified(let identity):
            return identity.changed ? "The server's identity has changed." : "The server's identity has not been verified yet."
        case .credentialsRequired: return "A password is required."
        case .authenticationFailed(let reason, _): return reason.isEmpty ? "Authentication failed." : "Authentication failed: \(reason)"
        case .protocolError(let msg): return "Protocol error: \(msg)"
        case .unsupportedEncoding(let e): return "The server sent an unsupported encoding (\(e))."
        case .network(let msg): return msg
        }
    }
}

/// Image for the remote cursor (cursor pseudo-encoding). RGBA, premultiplied, 8 bits/channel.
public struct RemoteCursor: Sendable {
    public let width: Int
    public let height: Int
    public let hotspotX: Int
    public let hotspotY: Int
    public let rgba: [UInt8]
}

/// All callbacks are delivered on the main thread, in order.
@MainActor
public protocol VNCClientDelegate: AnyObject {
    func vncClient(_ client: VNCClient, didChangePhase phase: VNCClient.Phase)
    func vncClient(_ client: VNCClient, didConnect desktopName: String, framebuffer: Framebuffer)
    func vncClient(_ client: VNCClient, didResize framebuffer: Framebuffer)
    func vncClientDidUpdateFramebuffer(_ client: VNCClient)
    func vncClient(_ client: VNCClient, didUpdateCursor cursor: RemoteCursor)
    func vncClient(_ client: VNCClient, didReceiveClipboard text: String)
    func vncClientDidRingBell(_ client: VNCClient)
    func vncClient(_ client: VNCClient, didChangeDesktopName name: String)
    /// `error` is nil when the disconnect was requested locally.
    func vncClient(_ client: VNCClient, didDisconnectWithError error: Error?)
}

public extension VNCClientDelegate {
    func vncClient(_ client: VNCClient, didChangeDesktopName name: String) {}
}

/// An RFB (VNC) client connection. Runs the protocol on a dedicated blocking network thread;
/// input methods may be called from any thread and are sent on a serial queue.
public final class VNCClient: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var host: String
        public var port: Int
        public var username: String?
        public var password: String?
        public var viewOnly: Bool
        public var shared: Bool
        public var connectTimeout: TimeInterval
        /// Pins (`ServerIdentity.pin`) of server keys the user has accepted.
        public var trustedServerKeys: [String]
        public var quality: PictureQuality

        public init(host: String, port: Int = 5900, username: String? = nil, password: String? = nil,
                    viewOnly: Bool = false, shared: Bool = true, connectTimeout: TimeInterval = 10,
                    trustedServerKeys: [String] = [], quality: PictureQuality = .balanced) {
            self.quality = quality
            self.trustedServerKeys = trustedServerKeys
            self.host = host
            self.port = port
            self.username = username
            self.password = password
            self.viewOnly = viewOnly
            self.shared = shared
            self.connectTimeout = connectTimeout
        }
    }

    public enum Phase: Equatable, Sendable {
        case connecting, authenticating, connected
    }

    public enum SecurityType: UInt8 {
        case none = 1, vnc = 2, ard = 30
        /// RSA-AES (TigerVNC, wayvnc on Raspberry Pi OS, RealVNC Server). "ne" = session not encrypted.
        case rsaAES = 5, rsaAESUnencrypted = 6, rsaAES256 = 129, rsaAES256Unencrypted = 130
        /// TightVNC's wrapper (tunnels + nested None/VNC auth).
        case tight = 16
        /// VeNCrypt: TLS / X.509 / Plain, used by TigerVNC, QEMU, libvirt, Proxmox.
        case veNCrypt = 19

        static func name(of type: UInt8) -> String {
            switch type {
            case 0: return "invalid"
            case 1: return "None"
            case 2: return "VNC password"
            case 5, 6, 129, 130: return "RSA-AES (\(type))"
            case 13, 14: return "RealVNC proprietary (\(type))"
            case 16: return "Tight"
            case 17: return "UltraVNC (17)"
            case 18: return "TLS (18)"
            case 19: return "VeNCrypt"
            case 20: return "GTK-VNC SASL"
            case 21: return "MD5 hash"
            case 22: return "xvp"
            case 30: return "Apple Remote Desktop"
            case 33, 35, 36: return "Apple (\(type))"
            case 113: return "UltraVNC MS-Logon II"
            default: return "type \(type)"
            }
        }

        static let rsaAESPreference: [SecurityType] = [.rsaAES256, .rsaAES, .rsaAES256Unencrypted, .rsaAESUnencrypted]
        var isRSAAES: Bool { Self.rsaAESPreference.contains(self) }
    }

    public let configuration: Configuration
    public weak var delegate: VNCClientDelegate?

    /// Pointer button bits.
    public static let buttonLeft: UInt8 = 1, buttonMiddle: UInt8 = 2, buttonRight: UInt8 = 4
    public static let wheelUp: UInt8 = 8, wheelDown: UInt8 = 16, wheelLeft: UInt8 = 32, wheelRight: UInt8 = 64

    /// Preference order matters: servers use the first one they support. CopyRect and the
    /// pseudo-encodings are capabilities rather than choices.
    static func encodings(for quality: PictureQuality) -> [Int32] {
        let fallbacks = [Encoding.hextile, Encoding.zlib, Encoding.coRRE, Encoding.rre, Encoding.copyRect, Encoding.raw]
        let pseudo = [Encoding.cursor, Encoding.xCursor, Encoding.desktopSize, Encoding.extendedDesktopSize,
                      Encoding.desktopName, Encoding.lastRect, ExtendedClipboard.pseudoEncoding]
        switch quality {
        case .lossless:
            // No JPEG quality level, so Tight stays lossless too. Low zlib effort = more fps.
            return [Encoding.zrle, Encoding.tight] + fallbacks + pseudo + [Encoding.compressLevel(1)]
        case .balanced:
            // TigerVNC's defaults: Tight, JPEG quality 8 (photo regions only), compression 2.
            return [Encoding.tight, Encoding.zrle] + fallbacks + pseudo + [Encoding.jpegQuality(8), Encoding.compressLevel(2)]
        case .lowBandwidth:
            return [Encoding.tight, Encoding.zrle] + fallbacks + pseudo + [Encoding.jpegQuality(5), Encoding.compressLevel(7)]
        }
    }

    private let lock = NSLock()
    private var stream: SocketStream?
    private var isConnected = false
    private var cancelled = false
    private var finished = false
    private var displayPending = false

    private let sendQueue = DispatchQueue(label: "peekvnc.send", qos: .userInteractive)
    private var framebuffer: Framebuffer?
    private var zrle: ZRLEDecoder?
    private var tight: TightDecoder?
    private var zlib: ZlibDecoder?
    /// The Tight security type was used, so ServerInit carries interaction capabilities.
    private var tightProtocol = false
    /// Whether the chosen auth method uses a username (for the credentials prompt on failure).
    private var authUsesUsername = false
    /// Extended Clipboard actions the server announced in its caps; nil = legacy Latin-1 cut text.
    /// Guarded by `lock`, like `localClipboard`.
    private var serverClipboardActions: UInt32?
    /// The last local clipboard text handed to `sendClipboard`, provided when the server asks.
    private var localClipboard: String?

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    // MARK: Lifecycle

    public func start() {
        let thread = Thread { [self] in run() }
        thread.name = "PeekVNC network"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    public func disconnect() {
        lock.lock()
        cancelled = true
        let s = stream
        lock.unlock()
        s?.shutdown()
    }

    private func run() {
        do {
            notify { $0.vncClient(self, didChangePhase: .connecting) }
            let s: SocketStream
            do {
                s = try SocketStream.connect(host: configuration.host, port: configuration.port, timeout: configuration.connectTimeout)
            } catch let e as SocketError {
                throw VNCError.network(e.localizedDescription)
            }
            lock.lock()
            stream = s
            let wasCancelled = cancelled
            lock.unlock()
            if wasCancelled { throw CancellationError() }

            try handshake(s)
            try initialize(s)
            try messageLoop(s)
        } catch {
            finish(error)
        }
    }

    private func finish(_ error: Error) {
        lock.lock()
        let wasCancelled = cancelled
        let alreadyFinished = finished
        finished = true
        isConnected = false
        stream = nil
        lock.unlock()
        guard !alreadyFinished else { return }

        let reported: Error?
        if wasCancelled || error is CancellationError {
            reported = nil
        } else if let e = error as? SocketError {
            reported = VNCError.network(e.localizedDescription)
        } else if error is AuthError {
            reported = VNCError.protocolError("Could not compute the authentication response.")
        } else {
            reported = error
        }
        notify { $0.vncClient(self, didDisconnectWithError: reported) }
    }

    private func notify(_ body: @escaping @MainActor (VNCClientDelegate) -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let d = self.delegate else { return }
                body(d)
            }
        }
    }

    // MARK: Handshake

    private func handshake(_ s: SocketStream) throws {
        let versionBytes = try s.bytes(12)
        let version = String(decoding: versionBytes, as: UTF8.self)
        guard version.hasPrefix("RFB "), let dot = version.firstIndex(of: "."),
              let major = Int(version[version.index(version.startIndex, offsetBy: 4)..<dot]),
              let minor = Int(version[version.index(after: dot)...].trimmingCharacters(in: .whitespacesAndNewlines)),
              major >= 3
        else {
            throw VNCError.unsupportedVersion(version.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // Newer majors (RealVNC 4.x/5.0) and Apple's 3.889 accept 3.8; UltraVNC's 3.4/3.6 are 3.3.
        let useMinor = major > 3 || minor >= 8 ? 8 : (minor == 7 ? 7 : 3)
        try s.write(Array("RFB 003.00\(useMinor)\n".utf8))

        notify { $0.vncClient(self, didChangePhase: .authenticating) }

        let type: UInt8
        if useMinor == 3 {
            let t = try s.u32()
            if t == 0 { throw VNCError.serverRefused(try readReason(s)) }
            guard t <= 255 else { throw VNCError.noSupportedSecurityType([]) }
            type = UInt8(t)
            guard SecurityType(rawValue: type) != nil else { throw VNCError.noSupportedSecurityType([type]) }
        } else {
            let count = Int(try s.u8())
            if count == 0 { throw VNCError.serverRefused(try readReason(s)) }
            let offered = try s.bytes(count)
            type = try chooseSecurityType(offered)
            try s.write([type])
        }

        try authenticate(s, type: type)

        // 3.8 always sends a SecurityResult; earlier versions only for non-None types.
        if useMinor >= 8 || type != SecurityType.none.rawValue {
            let result = try s.u32()
            if result != 0 {
                let reason = useMinor >= 8 ? (try? readReason(s)) ?? "" : ""
                throw VNCError.authenticationFailed(reason: reason, needsUsername: authUsesUsername)
            }
        }
    }

    private func chooseSecurityType(_ offered: [UInt8]) throws -> UInt8 {
        let hasUsername = !(configuration.username ?? "").isEmpty
        let hasPassword = configuration.password != nil
        if offered.contains(SecurityType.none.rawValue) { return SecurityType.none.rawValue }
        if let rsa = SecurityType.rsaAESPreference.first(where: { offered.contains($0.rawValue) }) {
            // Whether a username is needed is only known mid-handshake; ask for both up front.
            guard hasPassword else { throw VNCError.credentialsRequired(needsUsername: !hasUsername) }
            return rsa.rawValue
        }
        if offered.contains(SecurityType.ard.rawValue), hasUsername {
            guard hasPassword else { throw VNCError.credentialsRequired(needsUsername: true) }
            return SecurityType.ard.rawValue
        }
        if offered.contains(SecurityType.vnc.rawValue) {
            guard hasPassword else { throw VNCError.credentialsRequired(needsUsername: false) }
            return SecurityType.vnc.rawValue
        }
        // Wrappers whose inner method is only known mid-handshake.
        if offered.contains(SecurityType.tight.rawValue) { return SecurityType.tight.rawValue }
        if offered.contains(SecurityType.veNCrypt.rawValue) { return SecurityType.veNCrypt.rawValue }
        if offered.contains(SecurityType.ard.rawValue) {
            throw VNCError.credentialsRequired(needsUsername: true)
        }
        throw VNCError.noSupportedSecurityType(offered)
    }

    private func authenticate(_ s: SocketStream, type: UInt8) throws {
        guard let security = SecurityType(rawValue: type) else { throw VNCError.noSupportedSecurityType([type]) }
        switch security {
        case .none:
            return
        case .vnc:
            try vncAuth(s)
        case .tight:
            try tightSecurity(s)
        case .veNCrypt:
            try veNCrypt(s)
        case .rsaAES, .rsaAESUnencrypted, .rsaAES256, .rsaAES256Unencrypted:
            authUsesUsername = true
            guard let password = configuration.password else { throw VNCError.credentialsRequired(needsUsername: true) }
            try RSAAESAuth.authenticate(s, type: type, username: configuration.username, password: password,
                                        verifyServerKey: { message, bits in
                                            try self.verify(ServerIdentity.rsa(keyMessage: message, bits: bits,
                                                                               trusted: self.configuration.trustedServerKeys))
                                        })
        case .ard:
            authUsesUsername = true
            guard let password = configuration.password, let username = configuration.username, !username.isEmpty else {
                throw VNCError.credentialsRequired(needsUsername: true)
            }
            let generator = try s.u16()
            let keyLength = Int(try s.u16())
            guard keyLength > 0, keyLength <= 1024 else { throw VNCError.protocolError("Bad ARD key length \(keyLength)") }
            let prime = try s.bytes(keyLength)
            let serverKey = try s.bytes(keyLength)
            try s.write(try ARDAuth.response(generator: generator, prime: prime, serverPublicKey: serverKey,
                                             username: username, password: password))
        }
    }

    /// Trust on first use: continue only for a key the user has accepted before.
    private func verify(_ identity: ServerIdentity) throws {
        guard configuration.trustedServerKeys.contains(identity.pin) else {
            throw VNCError.serverIdentityUnverified(identity)
        }
    }

    private func vncAuth(_ s: SocketStream) throws {
        guard let password = configuration.password else { throw VNCError.credentialsRequired(needsUsername: false) }
        let challenge = try s.bytes(16)
        try s.write(try VNCAuth.response(challenge: challenge, password: password))
    }

    /// TightVNC security type: optional tunnel negotiation, then a list of auth capabilities.
    private func tightSecurity(_ s: SocketStream) throws {
        tightProtocol = true
        let tunnels = Int(try s.u32())
        guard tunnels < 256 else { throw VNCError.protocolError("Bad Tight tunnel count") }
        if tunnels > 0 {
            try s.skip(tunnels * 16)
            try s.write(be32(0)) // NOTUNNEL
        }
        let count = Int(try s.u32())
        guard count < 256 else { throw VNCError.protocolError("Bad Tight auth count") }
        if count == 0 { return }
        var codes: [Int32] = []
        for _ in 0..<count {
            codes.append(try s.s32())
            try s.skip(12) // vendor + name
        }
        if codes.contains(1) {
            try s.write(be32(1))
        } else if codes.contains(2) {
            guard configuration.password != nil else { throw VNCError.credentialsRequired(needsUsername: false) }
            try s.write(be32(2))
            try vncAuth(s)
        } else {
            throw VNCError.unsupportedSubtypes("The TightVNC server requires an unsupported authentication method (\(codes.map(String.init).joined(separator: ", "))).")
        }
    }

    /// VeNCrypt: picks the most secure subtype we have credentials for, upgrading to TLS if needed.
    private func veNCrypt(_ s: SocketStream) throws {
        let major = try s.u8(), minor = try s.u8()
        guard major == 0, minor >= 2 else {
            throw VNCError.unsupportedSubtypes("Unsupported VeNCrypt version \(major).\(minor).")
        }
        try s.write([0, 2])
        guard try s.u8() == 0 else { throw VNCError.serverRefused("VeNCrypt version not accepted") }
        let count = Int(try s.u8())
        var subtypes: [UInt32] = []
        for _ in 0..<count { subtypes.append(try s.u32()) }

        let plain: Set<UInt32> = [256, 259, 262]   // username + password
        let vnc: Set<UInt32> = [2, 258, 261]       // VNC password
        let hasUsername = !(configuration.username ?? "").isEmpty
        let hasPassword = configuration.password != nil
        func usable(_ t: UInt32) -> Bool {
            if plain.contains(t) { return hasUsername && hasPassword }
            if vnc.contains(t) { return hasPassword }
            return true
        }
        // X.509 (certificate) TLS first, then anonymous TLS, then unencrypted.
        let preference: [UInt32] = [262, 261, 260, 259, 258, 257, 2, 256, 1]
        guard let chosen = preference.first(where: { subtypes.contains($0) && usable($0) }) else {
            if subtypes.contains(where: plain.contains) { throw VNCError.credentialsRequired(needsUsername: true) }
            if subtypes.contains(where: vnc.contains) { throw VNCError.credentialsRequired(needsUsername: false) }
            throw VNCError.unsupportedSubtypes("The server only offers VeNCrypt methods Peek VNC doesn't support (\(subtypes.map(String.init).joined(separator: ", "))).")
        }
        try s.write(be32(chosen))

        if chosen >= 257 {
            guard try s.u8() == 1 else { throw VNCError.serverRefused("The server declined the TLS connection.") }
            do {
                try s.startTLS(anonymous: chosen <= 259)
                if chosen >= 260 { // X.509: pin the certificate before sending any credentials
                    try verify(ServerIdentity.x509(certificate: try s.peerCertificate(), trusted: configuration.trustedServerKeys))
                }
            } catch let e as SocketError {
                throw VNCError.network(e.localizedDescription)
            }
        }
        if plain.contains(chosen) {
            authUsesUsername = true
            let user = Array((configuration.username ?? "").utf8), pass = Array((configuration.password ?? "").utf8)
            try s.write(be32(UInt32(user.count)) + be32(UInt32(pass.count)) + user + pass)
        } else if vnc.contains(chosen) {
            try vncAuth(s)
        }
    }

    private func readReason(_ s: SocketStream) throws -> String {
        let length = Int(try s.u32())
        guard length < 1 << 20 else { throw VNCError.protocolError("Oversized reason string") }
        return String(decoding: try s.bytes(length), as: UTF8.self)
    }

    // MARK: Initialization

    private func initialize(_ s: SocketStream) throws {
        try s.write([configuration.shared ? 1 : 0])

        let width = Int(try s.u16())
        let height = Int(try s.u16())
        try s.skip(16) // server pixel format; we override it below
        let nameLength = Int(try s.u32())
        guard nameLength < 1 << 20 else { throw VNCError.protocolError("Oversized desktop name") }
        let name = String(decoding: try s.bytes(nameLength), as: UTF8.self)
        if tightProtocol {
            // Interaction capabilities: counts of server-message, client-message and encoding caps.
            let serverCaps = Int(try s.u16()), clientCaps = Int(try s.u16()), encodingCaps = Int(try s.u16())
            try s.skip(2 + (serverCaps + clientCaps + encodingCaps) * 16)
        }

        // 32bpp, depth 24, little-endian true colour, R<<16 G<<8 B: matches Framebuffer's BGRA layout.
        var setPixelFormat: [UInt8] = [0, 0, 0, 0, 32, 24, 0, 1]
        setPixelFormat += be16(255) + be16(255) + be16(255)
        setPixelFormat += [16, 8, 0, 0, 0, 0]
        try s.write(setPixelFormat)

        try s.write(Self.setEncodingsMessage(configuration.quality))

        zrle = try ZRLEDecoder()
        tight = try TightDecoder()
        zlib = try ZlibDecoder()
        let fb = Framebuffer(width: width, height: height)

        lock.lock()
        framebuffer = fb
        isConnected = true
        lock.unlock()

        try s.write(updateRequest(incremental: false, fb))
        notify { $0.vncClient(self, didConnect: name, framebuffer: fb) }
        notify { $0.vncClient(self, didChangePhase: .connected) }
    }

    // MARK: Message loop

    private func messageLoop(_ s: SocketStream) throws {
        while true {
            let type = try s.u8()
            switch type {
            case 0:
                try handleFramebufferUpdate(s)
            case 1: // SetColourMapEntries: we use true colour, just skip
                try s.skip(1)
                _ = try s.u16()
                let count = Int(try s.u16())
                try s.skip(count * 6)
            case 2:
                notify { $0.vncClientDidRingBell(self) }
            case 3:
                try s.skip(3)
                let rawLength = Int(Int32(bitPattern: try s.u32()))
                let length = abs(rawLength)
                guard length < 64 << 20 else { throw VNCError.protocolError("Oversized clipboard") }
                if rawLength < 0 {
                    guard length >= 4 else { throw VNCError.protocolError("Bad extended clipboard message") }
                    let flags = try s.u32()
                    try handleExtendedClipboard(flags: flags, payload: try s.bytes(length - 4))
                } else {
                    let text = ExtendedClipboard.decodeLegacy(try s.bytes(length))
                    notify { $0.vncClient(self, didReceiveClipboard: text) }
                }
            default:
                throw VNCError.protocolError("Unknown server message type \(type)")
            }
        }
    }

    private func handleFramebufferUpdate(_ s: SocketStream) throws {
        try s.skip(1)
        let count = Int(try s.u16())
        guard var fb = framebuffer, let zrle, let tight, let zlib else { return }
        let originalSize = (fb.width, fb.height)

        // Pipelining: request the next frame *before* decoding this one, so the server encodes
        // and sends it while we decode instead of waiting a full round trip per frame.
        try s.write(updateRequest(incremental: true, fb))

        for _ in 0..<count {
            let rect = PixelRect(x: Int(try s.u16()), y: Int(try s.u16()), width: Int(try s.u16()), height: Int(try s.u16()))
            let encoding = try s.s32()

            switch encoding {
            case Encoding.lastRect:
                break
            case Encoding.desktopSize:
                fb = resize(to: rect.width, rect.height)
                continue
            case Encoding.extendedDesktopSize:
                let screens = Int(try s.u8())
                try s.skip(3 + screens * 16)
                // y carries the status; non-zero is a reply to a resize request we never send.
                if rect.y == 0 { fb = resize(to: rect.width, rect.height) }
                continue
            case Encoding.cursor:
                try handleCursor(s, rect)
                continue
            case Encoding.xCursor:
                try handleXCursor(s, rect)
                continue
            case Encoding.desktopName:
                let length = Int(try s.u32())
                guard length < 1 << 20 else { throw VNCError.protocolError("Oversized desktop name") }
                let name = String(decoding: try s.bytes(length), as: UTF8.self)
                notify { $0.vncClient(self, didChangeDesktopName: name) }
                continue
            default:
                break
            }
            if encoding == Encoding.lastRect { break }

            guard fb.contains(rect) else {
                throw VNCError.protocolError("Rectangle \(rect) outside \(fb.width)x\(fb.height) framebuffer")
            }
            switch encoding {
            case Encoding.raw:
                try RawDecoder.decode(s, into: fb, rect)
            case Encoding.copyRect:
                let sx = Int(try s.u16()), sy = Int(try s.u16())
                guard fb.contains(PixelRect(x: sx, y: sy, width: rect.width, height: rect.height)) else {
                    throw VNCError.protocolError("CopyRect source outside framebuffer")
                }
                fb.copy(fromX: sx, fromY: sy, toX: rect.x, toY: rect.y, width: rect.width, height: rect.height)
            case Encoding.hextile:
                try HextileDecoder.decode(s, into: fb, rect)
            case Encoding.zrle:
                try zrle.decode(s, into: fb, rect)
            case Encoding.tight:
                try tight.decode(s, into: fb, rect)
            case Encoding.zlib:
                try zlib.decode(s, into: fb, rect)
            case Encoding.rre:
                try RREDecoder.decode(s, into: fb, rect, compact: false)
            case Encoding.coRRE:
                try RREDecoder.decode(s, into: fb, rect, compact: true)
            default:
                throw VNCError.unsupportedEncoding(encoding)
            }
            fb.markDirty(rect)
        }

        if (fb.width, fb.height) != originalSize {
            // The pipelined request covered the old size; ask for the whole new screen.
            try s.write(updateRequest(incremental: false, fb))
        }
        scheduleDisplay()
    }

    private func resize(to width: Int, _ height: Int) -> Framebuffer {
        let fb = Framebuffer(width: width, height: height)
        lock.lock()
        framebuffer = fb
        lock.unlock()
        notify { $0.vncClient(self, didResize: fb) }
        return fb
    }

    private func handleCursor(_ s: SocketStream, _ r: PixelRect) throws {
        let pixelBytes = r.width * r.height * 4
        let maskBytes = (r.width + 7) / 8 * r.height
        let pixels = try s.bytes(pixelBytes)
        let mask = try s.bytes(maskBytes)
        var rgba = [UInt8](repeating: 0, count: r.width * r.height * 4)
        let maskRow = (r.width + 7) / 8
        for y in 0..<r.height {
            for x in 0..<r.width {
                let visible = mask[y * maskRow + x / 8] & (0x80 >> UInt8(x % 8)) != 0
                guard visible else { continue }
                let i = (y * r.width + x) * 4
                rgba[i] = pixels[i + 2]
                rgba[i + 1] = pixels[i + 1]
                rgba[i + 2] = pixels[i]
                rgba[i + 3] = 255
            }
        }
        // For the cursor pseudo-encoding the rect origin is the hotspot.
        let cursor = RemoteCursor(width: r.width, height: r.height, hotspotX: r.x, hotspotY: r.y, rgba: rgba)
        notify { $0.vncClient(self, didUpdateCursor: cursor) }
    }

    /// X cursor pseudo-encoding: two colours plus a 1-bit bitmap and mask.
    private func handleXCursor(_ s: SocketStream, _ r: PixelRect) throws {
        guard r.width > 0, r.height > 0 else {
            let cursor = RemoteCursor(width: 0, height: 0, hotspotX: 0, hotspotY: 0, rgba: [])
            notify { $0.vncClient(self, didUpdateCursor: cursor) }
            return
        }
        let colors = try s.bytes(6) // foreground RGB, background RGB
        let rowBytes = (r.width + 7) / 8
        let bitmap = try s.bytes(rowBytes * r.height)
        let mask = try s.bytes(rowBytes * r.height)
        var rgba = [UInt8](repeating: 0, count: r.width * r.height * 4)
        for y in 0..<r.height {
            for x in 0..<r.width {
                let bit = UInt8(0x80) >> UInt8(x % 8)
                guard mask[y * rowBytes + x / 8] & bit != 0 else { continue }
                let c = bitmap[y * rowBytes + x / 8] & bit != 0 ? 0 : 3
                let i = (y * r.width + x) * 4
                rgba[i] = colors[c]; rgba[i + 1] = colors[c + 1]; rgba[i + 2] = colors[c + 2]; rgba[i + 3] = 255
            }
        }
        let cursor = RemoteCursor(width: r.width, height: r.height, hotspotX: r.x, hotspotY: r.y, rgba: rgba)
        notify { $0.vncClient(self, didUpdateCursor: cursor) }
    }

    /// Coalesces display notifications so the main thread never falls behind the network.
    private func scheduleDisplay() {
        lock.lock()
        if displayPending { lock.unlock(); return }
        displayPending = true
        lock.unlock()
        notify { d in
            self.lock.lock()
            self.displayPending = false
            self.lock.unlock()
            d.vncClientDidUpdateFramebuffer(self)
        }
    }

    private func updateRequest(incremental: Bool, _ fb: Framebuffer) -> [UInt8] {
        [3, incremental ? 1 : 0] + be16(0) + be16(0) + be16(UInt16(clamping: fb.width)) + be16(UInt16(clamping: fb.height))
    }

    // MARK: Input (any thread)

    public func sendKey(_ keysym: UInt32, down: Bool) {
        guard !configuration.viewOnly else { return }
        send([4, down ? 1 : 0, 0, 0] + be32(keysym))
    }

    public func sendPointer(x: Int, y: Int, buttons: UInt8) {
        guard !configuration.viewOnly else { return }
        send([5, buttons] + be16(UInt16(clamping: max(x, 0))) + be16(UInt16(clamping: max(y, 0))))
    }

    /// Offers local clipboard text to the server: UTF-8 via Extended Clipboard when the server
    /// supports it, otherwise as Latin-1 cut text (characters outside Latin-1 become "?").
    public func sendClipboard(_ text: String) {
        guard !configuration.viewOnly else { return }
        lock.lock()
        localClipboard = text
        let actions = serverClipboardActions
        lock.unlock()
        if let actions {
            announceClipboard(text, serverActions: actions)
        } else {
            let bytes = Array(text.data(using: .isoLatin1, allowLossyConversion: true) ?? Data())
            send([6, 0, 0, 0] + be32(UInt32(bytes.count)) + bytes)
        }
    }

    private func announceClipboard(_ text: String, serverActions: UInt32) {
        typealias X = ExtendedClipboard
        if serverActions & X.notify != 0 {
            send(X.message(type: 6, flags: X.notify | X.text)) // server requests it when it wants it
        } else if serverActions & X.provide != 0 {
            send(X.provideMessage(type: 6, text: text))
        }
    }

    /// Runs on the reader thread.
    private func handleExtendedClipboard(flags: UInt32, payload: [UInt8]) throws {
        typealias X = ExtendedClipboard
        if flags & X.caps != 0 {
            lock.lock()
            serverClipboardActions = flags & X.actionMask
            let local = configuration.viewOnly ? nil : localClipboard
            lock.unlock()
            send(X.capsMessage(type: 6))
            // Anything sent before the caps went out as Latin-1; offer it again in full.
            if let local { announceClipboard(local, serverActions: flags & X.actionMask) }
            return
        }
        lock.lock()
        let serverActions = serverClipboardActions ?? 0
        let local = configuration.viewOnly ? nil : localClipboard
        lock.unlock()
        switch flags & X.actionMask {
        case X.notify:
            if flags & X.text != 0, serverActions & X.request != 0 {
                send(X.message(type: 6, flags: X.request | X.text))
            }
        case X.request:
            if flags & X.text != 0, let local, serverActions & X.provide != 0 {
                send(X.provideMessage(type: 6, text: local))
            }
        case X.peek:
            if serverActions & X.notify != 0 {
                send(X.message(type: 6, flags: X.notify | (local == nil ? 0 : X.text)))
            }
        case X.provide:
            if let text = try X.decodeProvide(flags: flags, payload: payload) {
                notify { $0.vncClient(self, didReceiveClipboard: text) }
            }
        default:
            break // unknown action: ignore, as the extension requires
        }
    }

    static func setEncodingsMessage(_ quality: PictureQuality) -> [UInt8] {
        let list = encodings(for: quality)
        return [2, 0] + be16(UInt16(list.count)) + list.flatMap { be32(UInt32(bitPattern: $0)) }
    }

    /// Switches encodings mid-session (allowed by RFB) and repaints the screen in the new quality.
    public func setQuality(_ quality: PictureQuality) {
        send(Self.setEncodingsMessage(quality))
        requestRefresh()
    }

    /// Requests a full (non-incremental) refresh of the screen.
    public func requestRefresh() {
        lock.lock()
        let fb = framebuffer
        lock.unlock()
        guard let fb else { return }
        send(updateRequest(incremental: false, fb))
    }

    private func send(_ message: [UInt8]) {
        lock.lock()
        let s = isConnected ? stream : nil
        lock.unlock()
        guard let s else { return }
        sendQueue.async { try? s.write(message) }
    }
}

@inline(__always) func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
@inline(__always) func be32(_ v: UInt32) -> [UInt8] {
    [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
}
