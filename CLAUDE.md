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

## Layout

- `Sources/PeekCore`: a library with no UI and no AppKit. It holds the RFB protocol, decoders, auth, persistence and Keychain code, and everything in it is unit-testable.
- `Sources/PeekVNC`: the app shell (SwiftUI scenes, plus AppKit views for rendering and input).
- `Sources/CZlib`: a system-library module map over `<zlib.h>`.
- `Support/Info.plist`: copied into the bundle by `scripts/build-app.sh`. Bump versions here.

The package uses `swift-tools-version: 5.10`, so the code compiles in Swift 5 language mode (no strict concurrency).

## Architecture

**Threading model (the key thing to understand).** `VNCClient` runs the whole protocol on one dedicated `Thread` doing *blocking* reads through `SocketStream`, a BSD socket with its own read buffer. It does not use Network.framework or async/await, because decoders read many small fields and blocking reads keep them simple and fast. Input methods (`sendKey`, `sendPointer`, …) can be called from any thread and write on a serial `sendQueue`. `SocketStream.write` is locked, so one `write` call is always one complete RFB message. All delegate callbacks reach the main actor through `DispatchQueue.main.async` + `MainActor.assumeIsolated`, in order. `disconnect()` calls `shutdown()` on the socket to unblock the reader thread, and a local disconnect is reported as `error == nil`.

**Pixel pipeline.** The client always sends `SetPixelFormat` for 32bpp / depth 24 / little-endian / R<<16 G<<8 B. That makes server pixels land in memory as BGRA, the same layout as `Framebuffer` and the `'BGRA'` IOSurfaces, so decoders copy pixels almost verbatim. The only change is ORing in alpha `0xFF000000`; every write path must do that or the pixels show up transparent. ZRLE "CPIXELs" are therefore 3 bytes. If you change the negotiated pixel format, every decoder and the cursor conversion have to change too.

**Rendering.** Decoders write into `Framebuffer` (plain memory) on the network thread and call `markDirty` once per rect. `scheduleDisplay()` coalesces those into at most one pending main-thread `vncClientDidUpdateFramebuffer` at a time. `FramebufferView.present()` then copies the dirty region into one of **two IOSurfaces** and sets that one as `contentLayer.contents`. Swapping surfaces is deliberate: changing the visible surface in place would need the private `-[CALayer setContentsChanged]`. Each surface also has to receive the region it missed while the other one was on screen; that is what `pendingForNext` tracks. Torn reads from the framebuffer are accepted by design.

**Flow control.** As soon as a FramebufferUpdate is fully decoded, the client sends the next *incremental* update request. The server is never polled on a timer.

**Encodings** (`Decoders.swift`, listed in `VNCClient.encodings` in preference order): ZRLE, Hextile, CopyRect and Raw, plus the pseudo-encodings Cursor, DesktopSize, ExtendedDesktopSize and LastRect. The ZRLE `Inflater` is a single zlib stream that persists for the whole connection, as the spec requires; never reset it between rects. Before decoding, `handleFramebufferUpdate` checks every rect against the framebuffer bounds, and fills are clipped. Keep both checks whenever you add a decoder, because the server is untrusted input.

**Auth.** None (1), VNC (2: DES with bit-reversed key bytes) and Apple Remote Desktop (30), which is what macOS Screen Sharing uses with a username. ARD uses Diffie-Hellman via the small Montgomery `BigUInt`, MD5 of the shared secret as the AES-128-ECB key, and a 128-byte username/password block. `chooseSecurityType` prefers None, then ARD when a username is set, then VNC. If credentials are missing, the client fails *before* sending anything, with `VNCError.credentialsRequired(needsUsername:)`. The UI then shows `CredentialsSheet` and reconnects: credentials are retried by reconnecting, not by prompting mid-handshake.

**Persistence.**
- `EndpointStore` (a `@MainActor ObservableObject`) writes `~/Library/Application Support/Peek VNC/endpoints.json`. `Endpoint.init(from:)` uses `decodeIfPresent` with defaults for every field except `id` and `host`, so new fields have to follow the same pattern to keep old files loading.
- Passwords never go into that JSON. `KeychainStore` keeps them as generic-password items: service `com.peekvnc.PeekVNC.credentials`, account = endpoint UUID.
- Ad-hoc signed builds change identity on every rebuild, so macOS may ask for Keychain access again after a rebuild. That is expected.

**App shell.**
- `PeekVNCApp` has three scenes: a single `Window` (`ConnectionsView`: saved endpoints plus Bonjour `_rfb._tcp` "Nearby" servers via `BonjourBrowser`), a `WindowGroup(for: UUID.self)` with one session window per endpoint id, and `Settings`.
- Each session window owns a `SessionController`, which is the `VNCClientDelegate` and bridges the client to `RemoteDesktopView` (an `NSScrollView` for fit / actual-size) → `FramebufferView` (rendering, mouse and keyboard → keysyms, remote cursor as an `NSCursor`).
- Clipboard sync is Latin-1 RFB cut text. It pushes the local clipboard when the window becomes key and pulls the remote one on `ServerCutText`.

**Keyboard specifics.**
- Keys map from `charactersIgnoringModifiers` and virtual key codes (`KeySym.swift`); modifiers are sent as separate key events.
- ⌘ maps according to the `commandKeyMapping` default (Super by default).
- ⌘-combinations arrive in `performKeyEquivalent` and are sent as an immediate press+release, because AppKit doesn't reliably deliver their keyUp.
- Held keys and buttons are released on focus loss (`releaseAllInput`) so nothing gets stuck on the remote.

## Testing notes

- `ClientTests` drive a real `VNCClient` against `FakeServer`, a scripted RFB server on a loopback socket that reuses `SocketStream` for its own I/O. Add protocol features there end-to-end.
- Crypto and bignum tests use fixed vectors from `openssl enc -des-ecb` and Python's `pow()`. Regenerate them the same way if you need more.
- `testKeychainRoundTrip` touches the real login keychain, under a unique throwaway service name.
