# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Peek VNC is a native macOS (14+) VNC viewer: SwiftUI + AppKit, a from-scratch RFB client in Swift, and no third-party dependencies (system zlib, CommonCrypto, CryptoKit, Security).

## Commands

```sh
swift build                      # debug build of everything
swift test                       # all tests
swift test --filter DecoderTests                      # one test class
swift test --filter ClientTests/testAuthFailureCarriesReason   # one test
make app                         # release build → "build/Peek VNC.app" (ad-hoc signed)
make run                         # make app + open it
CODESIGN_IDENTITY="Developer ID Application: …" make app   # sign with a real identity
```

Use `make run` to try the app, not `swift run`. Without the `.app` bundle there is no Info.plist, so there is no local-network usage string, no Bonjour entitlement text and no icon. `scripts/make-icon.swift` draws the icon in code, and `build-app.sh` caches its output in `build/AppIcon.icns`.

SwiftPM links with `--sysroot`, so clang can't read the SDK version and stamps the binary `sdk 14.0` (the deployment target). AppKit keys Liquid Glass off that stamp, so a plain SwiftPM binary renders in the legacy pre-macOS-26 style. `build-app.sh` rewrites the stamp with `vtool` (minos stays 14.0) before signing; check it with `otool -l … | grep -A4 LC_BUILD_VERSION`. Glass APIs are wrapped in `Glass.swift` (`glassCard`, `prominentGlassButton`, `glassButton`) with material/bordered fallbacks for macOS 14–15.

## Layout

- `Sources/PeekCore`: a library with no UI and no AppKit. It holds the RFB protocol, decoders, auth, persistence and Keychain code, and everything in it is unit-testable.
- `Sources/PeekVNC`: the app shell (SwiftUI scenes, plus AppKit views for rendering and input).
- `Sources/CZlib`: a system-library module map over `<zlib.h>`.
- `Sources/CTLS`: a tiny C wrapper around SecureTransport, the TLS for VeNCrypt. It lives in C because SecureTransport is deprecated: the pragma there keeps the warnings out of the Swift build, and the deprecated API is the only built-in way to run TLS over an existing BSD socket. Server certificates are accepted without verification.
- `Support/Info.plist`: copied into the bundle by `scripts/build-app.sh`. Bump versions here.

The package uses `swift-tools-version: 5.10`, so the code compiles in Swift 5 language mode (no strict concurrency).

## Architecture

**Threading model (the key thing to understand).** `VNCClient` runs the whole protocol on one dedicated `Thread` doing *blocking* reads through `SocketStream`, a BSD socket with its own read buffer. It does not use Network.framework or async/await, because decoders read many small fields and blocking reads keep them simple and fast. Input methods (`sendKey`, `sendPointer`, …) can be called from any thread and write on a serial `sendQueue`. `SocketStream.write` is locked, so one `write` call is always one complete RFB message. All delegate callbacks reach the main actor through `DispatchQueue.main.async` + `MainActor.assumeIsolated`, in order. `disconnect()` calls `shutdown()` on the socket to unblock the reader thread, and a local disconnect is reported as `error == nil`.

**Pixel pipeline.** The client always sends `SetPixelFormat` for 32bpp / depth 24 / little-endian / R<<16 G<<8 B. That makes server pixels land in memory as BGRA, the same layout as `Framebuffer` and the `'BGRA'` IOSurfaces, so decoders copy pixels almost verbatim. The only change is ORing in alpha `0xFF000000`; every write path must do that or the pixels show up transparent. ZRLE "CPIXELs" are therefore 3 bytes. If you change the negotiated pixel format, every decoder and the cursor conversion have to change too.

**Rendering.**
- Decoders write into `Framebuffer` (plain memory) on the network thread and call `markDirty` once per rect.
- Presentation is paced by a `CADisplayLink` in `FramebufferView`, which follows the screen's vsync (up to 120 Hz on ProMotion), not by the client's update callbacks. On each tick, `present()` copies the dirty region into one of **two IOSurfaces** and sets that one as `contentLayer.contents`.
- Swapping surfaces is deliberate: changing the visible surface in place would need the private `-[CALayer setContentsChanged]`. Each surface also has to receive the region it missed while the other one was on screen; that is what `pendingForNext` tracks.
- Torn reads from the framebuffer are accepted by design.
- The display link has to be stopped when the view leaves its window (`dismantleNSView`/`viewDidMoveToWindow`). It retains its target.
- Scaling filter: nearest-neighbour at exact integer device-pixel scales (1:1, 2×), linear otherwise.

**Flow control and quality.**
- Update requests are *pipelined*: the next incremental request goes out as soon as a FramebufferUpdate header is read, so the server encodes the next frame while the client decodes this one. After a resize inside an update, the client also sends a full request.
- The server is never polled on a timer. ContinuousUpdates/Fence are not implemented.
- `PictureQuality` (stored per endpoint, switchable live with `VNCClient.setQuality`, which resends SetEncodings) only changes the encoding list:
  - Lossless: ZRLE first, and Tight without a JPEG level, so it stays lossless.
  - Balanced (the default; TigerVNC's defaults): Tight first, JPEG quality 8, compression level 2. Servers apply JPEG only to photo-like regions.
  - Low bandwidth: Tight, JPEG quality 5, compression level 7.
- Decoding is not the bottleneck: a worst-case 1080p ZRLE frame decodes in about 1 ms in a release build.

**Encodings** (`Decoders.swift`, listed in `VNCClient.encodings` in preference order: servers use the first one they support):
- Real encodings: ZRLE, Tight (fill, JPEG via ImageIO, and basic zlib with copy/palette/gradient filters), Hextile, Zlib, CoRRE, RRE, CopyRect and Raw.
- Pseudo-encodings: Cursor, XCursor, DesktopSize, ExtendedDesktopSize, DesktopName, LastRect, Tight JPEG quality 9 and compression level 6.
- Pixel formats differ: ZRLE's CPIXEL is 3 bytes **B,G,R**, while Tight's TPIXEL is 3 bytes **R,G,B**.
- Zlib streams persist for the whole connection: one for ZRLE, one for Zlib, four for Tight. Tight resets a stream only when the server's control byte asks for it. Never reset them between rects otherwise.
- Before decoding, `handleFramebufferUpdate` checks every rect against the framebuffer bounds, and fills and subrects are clipped. Keep both checks whenever you add a decoder, because the server is untrusted input.

**Version negotiation.** The client answers `RFB 003.008` to 3.8+, Apple's 3.889, and any major above 3 (RealVNC sends 4.x/5.0). It answers 3.7 to 3.7, and 3.3 to everything else, including UltraVNC's 3.4/3.6.

**Auth.** Supported security types:
- None (1).
- VNC (2): DES with bit-reversed key bytes.
- RSA-AES (5, 6, 129, 130; `RSAAES.swift`): TigerVNC's "RA2" family. Used by wayvnc (Raspberry Pi OS Bookworm) and RealVNC Server.
  - Steps: RSA key exchange → keys derived from SHA-1/SHA-256 of both randoms → AES-EAX framed channel → key-hash check → credentials.
  - `SocketStream.enableEncryption` switches the stream to `EAXChannel` framing, and any bytes already buffered are treated as ciphertext. Types 5 and 129 stay encrypted for the whole session; the "ne" types (6, 130) call `disableEncryption()` after sending credentials.
  - Tight (16): TightVNC's wrapper.
  - The client always picks no tunnel, then the nested None or VNC auth.
  - When this type was used, ServerInit is followed by an *interaction-capabilities* block. `initialize` must skip it (`tightProtocol`).
- VeNCrypt (19): TigerVNC, QEMU, libvirt and Proxmox.
  - Subtypes, in order of preference: X509 (certificate TLS) > TLS (anonymous TLS) > unencrypted. Within each, the client prefers one it has credentials for.
  - The TLS* subtypes need anonymous DH suites. SecureTransport still provides them, but they haven't been tested against a real server.
  - `SocketStream.startTLS` routes all later socket I/O through `peek_tls_*`.
- Apple Remote Desktop (30): macOS Screen Sharing with a username. Diffie-Hellman via the small Montgomery `BigUInt`, MD5 of the shared secret as the AES-128-ECB key, and a 128-byte username/password block.

**Server identity (TOFU, like TigerVNC).**
- RSA-AES server keys and VeNCrypt X.509 certificates are checked against `Configuration.trustedServerKeys`. These come from `Endpoint.trustedServerKeys`, as pins of the form `rsa:<sha256>` / `x509:<sha256>`.
- The check happens before any credentials are sent. An unknown or changed key fails with `VNCError.serverIdentityUnverified(ServerIdentity)`, and `ServerIdentitySheet` shows the fingerprint.
- Accepting (`SessionController.trustServerIdentity`) stores the pin, replacing any earlier key of the same kind, and reconnects.
- The RSA fingerprint shown is TigerVNC's format (the first 8 bytes of SHA-1 over the key message), so users can compare it with TigerVNC. Pinning always uses the full SHA-256.
- Anonymous TLS (VeNCrypt TLS*) has no identity to pin.

`chooseSecurityType` prefers None, then RSA-AES, then ARD when a username is set, then VNC, then Tight, then VeNCrypt. Missing credentials make the client fail with `VNCError.credentialsRequired(needsUsername:)`, which the UI turns into `CredentialsSheet` and a reconnect. Credentials are never prompted for mid-handshake. For the wrapper types (RSA-AES, Tight, VeNCrypt), that error can come mid-handshake, once the server reveals what it needs. `authUsesUsername` decides whether a failed login prompts for a username too. When nothing usable is offered, `SecurityType.name(of:)` names the offered types in the error.

**Persistence.**
- `EndpointStore` (a `@MainActor ObservableObject`) writes `~/Library/Application Support/Peek VNC/endpoints.json`. `Endpoint.init(from:)` uses `decodeIfPresent` with defaults for every field except `id` and `host`, so new fields have to follow the same pattern to keep old files loading.
- Each endpoint has an icon: `symbol` (an SF Symbol name; `Endpoint.resolvedSymbol` falls back to `display` if this macOS lacks it) and `tint` (`EndpointTint`, mapped to system colours in the app). The editor offers `EndpointSymbols.all`.
- Screen previews: `ScreenPreviewStore` writes a downscaled JPEG per endpoint id to `~/Library/Application Support/Peek VNC/Previews/`. `SessionController` captures one 4 s after connecting, then every minute and when the session ends, but only after the first framebuffer update, so previews are never blank. The app-side `ScreenPreviews.shared` encodes off the main thread and bumps `revision` so the detail pane reloads. The `showScreenPreviews` default (on) gates capture and display, and turning it off deletes all previews.
- Passwords never go into that JSON. `KeychainStore` keeps them as generic-password items: service `com.peekvnc.PeekVNC.credentials`, account = endpoint UUID.
- Ad-hoc signed builds change identity on every rebuild, so macOS may ask for Keychain access again after a rebuild. That is expected.

**App shell.**
- `PeekVNCApp` has three scenes: a single `Window` (`ConnectionsView`: saved endpoints plus Bonjour `_rfb._tcp` "Nearby" servers via `BonjourBrowser`), a `WindowGroup(for: UUID.self)` with one session window per endpoint id, and `Settings`.
- Closing the main window with the red button quits the whole app (`QuitWhenWindowCloses`), and so does closing the last window of any kind. Closing a session window closes only that session.
- Session windows have no toolbar, which keeps the title bar slim. Their actions live in the **Connection** menu (`SessionCommands`, which reaches the focused window's controller through `@FocusedObject`/`.focusedSceneObject`). All of its shortcuts use ⌃⌘, because `FramebufferView.performKeyEquivalent` keeps every ⌃⌘ combination local and forwards other ⌘ shortcuts to the remote.
- Each session window owns a `SessionController`, which is the `VNCClientDelegate` and bridges the client to `RemoteDesktopView` (an `NSScrollView` for fit / actual-size) → `FramebufferView` (rendering, mouse and keyboard → keysyms, remote cursor as an `NSCursor`).
- Clipboard sync (`Clipboard.swift`): the client advertises the Extended Clipboard pseudo-encoding (0xC0A1E5CE). When the server answers with caps, text goes both ways as UTF-8 via notify → request → provide; each provide is its own zlib stream. Otherwise it falls back to legacy cut text: Latin-1 out, and in, UTF-8 when the bytes are valid UTF-8 (several servers send it), else Latin-1. `VNCClient` keeps the last `sendClipboard` text to answer the server's requests.
- The local clipboard is pushed when the window becomes key and before forwarding ⌘/⌃ shortcuts, so a paste on the remote sees the latest Mac copy. Remote copies land on the Mac pasteboard (also in view-only sessions) with a "Copied from …" toast. **Type Clipboard as Keystrokes** (⌃⌘V, `KeySym.typing`) types the text for places that ignore clipboard sync, after releasing the held ⌃⌘.

**Keyboard specifics.**
- Keys map from `charactersIgnoringModifiers` and virtual key codes (`KeySym.swift`); modifiers are sent as separate key events.
- ⌘ maps according to the `commandKeyMapping` default (Super by default).
- ⌘-combinations arrive in `performKeyEquivalent` and are sent as an immediate press+release, because AppKit doesn't reliably deliver their keyUp.
- Held keys and buttons are released on focus loss (`releaseAllInput`) so nothing gets stuck on the remote.

## Testing notes

- `ClientTests` drive a real `VNCClient` against `FakeServer`, a scripted RFB server on a loopback socket that reuses `SocketStream` for its own I/O. Add protocol features there end-to-end.
- Crypto and bignum tests use fixed vectors from `openssl enc -des-ecb`, Python's `pow()`, RFC 4493 (CMAC) and the EAX paper.
- `RSAAESTests` contains an independent server-side implementation of the RA2 handshake.
- `CompatibilityTests` cover the other encodings and auth wrappers; `Deflater` there produces server-side zlib streams.
- VeNCrypt TLS isn't in the suite, because `FakeServer` can't do TLS. It was checked by hand against a Python `ssl` server with a self-signed certificate (X509Vnc). Regenerate them the same way if you need more.
- `testKeychainRoundTrip` touches the real login keychain, under a unique throwaway service name.
