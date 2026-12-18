<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Peek VNC icon">
</p>

<h1 align="center">Peek VNC</h1>

<p align="center">A fast, native VNC viewer for macOS.</p>

Peek VNC connects to remote desktops over VNC: Raspberry Pis, Macs with Screen Sharing, Linux and Windows machines. It's written in Swift with SwiftUI and AppKit, with no third-party dependencies, and it implements the VNC protocol itself.

## Features

- **Manage many servers.** Save connections, search them, and connect with a double-click. Each session opens in its own window.
- **Finds servers on your network.** Macs and other machines that advertise VNC over Bonjour appear under **Nearby**.
- **Remembers passwords securely.** Passwords are stored in the macOS Keychain, never in a plain file.
- **Verifies server identity.** For encrypted connections, it shows the server's fingerprint on first contact (in the same format as TigerVNC) and warns you if it ever changes.
- **Fast.**
  - It asks for the next frame while still drawing the current one.
  - It redraws only the parts of the screen that changed, in step with your display's refresh rate (up to 120 Hz on ProMotion screens).
  - It shows the remote mouse pointer locally, so it feels responsive.
- **Picture quality you can switch while connected:**
  - **Balanced** (default): sharp text, with JPEG only for photos and video.
  - **Lossless**: pixel-perfect.
  - **Low Bandwidth**: for slow connections.
- **Fit to window or actual size**, plus full screen. Text stays pixel-perfect at exact 1× and 2× scales.
- **Clipboard sync** of plain text between your Mac and the remote computer.
- **View-only mode** for watching without sending keyboard or mouse input.

## Compatibility

| Server | How to log in |
|---|---|
| Raspberry Pi OS (wayvnc or RealVNC Server) | Your Pi username and password (RSA-AES encryption) |
| macOS Screen Sharing | Your Mac username and password |
| TigerVNC, QEMU, libvirt, Proxmox | VNC password, or username and password over TLS (VeNCrypt) |
| TightVNC, UltraVNC, x11vnc, libvncserver and others | VNC password |

**Protocol support:**
- RFB versions 3.3 to 3.8, Apple's 3.889, and RealVNC's 4.x/5.0.
- Logins: None, VNC password, RSA-AES (RA2), Apple Remote Desktop, VeNCrypt (X.509, TLS, Plain) and TightVNC.
- Encodings: Tight (with JPEG), ZRLE, Hextile, Zlib, RRE, CoRRE, CopyRect and Raw, plus cursor, desktop resize and desktop-name updates.

Peek VNC's test suite runs against scripted test servers. It hasn't yet been tested against every real server in the table. If one doesn't work, please open an issue with the error message. When a server only offers login methods Peek VNC doesn't support, the error names them.

## Requirements

- macOS 14 Sonoma or later
- To build: Xcode 15 or later (or its command-line tools)

## Building and installing

There are no prebuilt downloads yet; build it from source:

```sh
git clone https://github.com/inzhefop/peek-vnc.git
cd peek-vnc
make run          # builds "build/Peek VNC.app" and opens it
```

To install, copy the app into Applications:

```sh
make app
cp -R "build/Peek VNC.app" /Applications/
```

The app is signed for local use only, so macOS may ask once to allow it to read saved passwords after each rebuild. To sign with your own Developer ID, run `CODESIGN_IDENTITY="Developer ID Application: …" make app`.

On first launch, macOS asks whether Peek VNC may access your local network. Allow it, or Peek VNC can't reach computers on your network.

## Getting started

1. Click **+** (or press ⌘N) and enter the server's address, e.g. `raspberrypi.local`, `192.168.1.20` or `myserver:5901`. A short port like `:1` means VNC display 1 (port 5901).
2. Click **Connect**. If the server needs a login, Peek VNC asks for it and can save it in the Keychain.
3. For encrypted servers, the first connection shows the server's fingerprint. Check it matches the server's, then click **Trust and Connect**.

**Raspberry Pi:** turn on VNC with `sudo raspi-config` → *Interface Options* → *VNC*, then log in with your Pi user account.

**Mac:** turn on *System Settings* → *General* → *Sharing* → *Screen Sharing*, then log in with a user account on that Mac.

## Keyboard and shortcuts

When a session window is active, your keyboard goes to the remote computer, including most ⌘ shortcuts. These stay with Peek VNC:

| Shortcut | Action |
|---|---|
| ⌃⌘1 / ⌃⌘2 | Fit to Window / Actual Size |
| ⌃⌘0 | Resize window to fit the remote screen |
| ⌃⌘⌫ | Send Ctrl-Alt-Delete |
| ⌃⌘R | Refresh the screen |
| ⌃⌘D | Disconnect / Reconnect |
| ⌃⌘F | Full screen |
| ⌘Q, ⌘H, ⌘\` | Quit, hide, cycle windows |

These actions are also in the **Connection** menu. In **Settings** you can choose what ⌘ is sent as: Super (which Macs treat as ⌘), Control (so ⌘C/⌘V act as Ctrl+C/Ctrl+V on Windows and Linux) or Alt. You can also stop ⌘ shortcuts going to the remote computer. In Actual Size mode, hold ⌥ while scrolling to pan the view.

Closing the main window quits Peek VNC; closing a session window ends just that session.

## Security notes

- **Encryption depends on the server.** RSA-AES and VeNCrypt TLS sessions are encrypted. Plain VNC, TightVNC and Apple Remote Desktop sessions are **not** encrypted after login, so use them only on networks you trust, or through an SSH tunnel or VPN.
- **Server identity** is checked trust-on-first-use, like TigerVNC: the first key a server presents is remembered for that connection, and a different key later produces a warning. TLS certificates are pinned this way, not checked against a certificate authority. VeNCrypt's anonymous TLS modes have no identity to check.
- **Passwords** are stored in your login Keychain. Saved connections, without passwords, are kept in `~/Library/Application Support/Peek VNC/endpoints.json`.

## Not supported yet

- H.264 video encoding, file transfer and audio
- Clipboard text outside Latin-1, because of a limit of the standard VNC clipboard
- RealVNC's proprietary logins, UltraVNC MS-Logon, and Apple's newer login methods (on a Mac that only offers those, turn on "VNC viewers may control screen with password" in its Screen Sharing settings)
- The ContinuousUpdates protocol extension

## Development

```sh
swift build                       # debug build
swift test                        # run the test suite
swift test --filter DecoderTests  # run one test class
```

The code is split into `PeekCore`, which handles the protocol, decoders, encryption and storage and has no UI, and `PeekVNC`, the macOS app. [CLAUDE.md](CLAUDE.md) explains the architecture in detail: threading, the rendering pipeline, and how each login method works.

## License

Peek VNC is released under the [MIT License](LICENSE).
