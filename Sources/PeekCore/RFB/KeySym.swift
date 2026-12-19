/// What the Mac ⌘ key is sent as.
public enum CommandKeyMapping: String, CaseIterable, Identifiable, Sendable {
    /// Super/Windows key. macOS servers treat it as ⌘.
    case superKey = "super"
    /// Control, so ⌘C/⌘V behave like Ctrl+C/Ctrl+V on Windows and Linux.
    case control = "control"
    case alt = "alt"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .superKey: return "Super (Windows key / ⌘ on Macs)"
        case .control: return "Control"
        case .alt: return "Alt"
        }
    }
}

/// X11 keysyms, as used by the RFB KeyEvent message.
public enum KeySym {
    public static let backspace: UInt32 = 0xFF08
    public static let tab: UInt32 = 0xFF09
    public static let returnKey: UInt32 = 0xFF0D
    public static let escape: UInt32 = 0xFF1B
    public static let delete: UInt32 = 0xFFFF
    public static let shiftL: UInt32 = 0xFFE1, shiftR: UInt32 = 0xFFE2
    public static let controlL: UInt32 = 0xFFE3, controlR: UInt32 = 0xFFE4
    public static let capsLock: UInt32 = 0xFFE5
    public static let altL: UInt32 = 0xFFE9, altR: UInt32 = 0xFFEA
    public static let superL: UInt32 = 0xFFEB, superR: UInt32 = 0xFFEC

    /// Keysyms for keys identified by macOS virtual key code (non-character keys).
    static let specialKeys: [UInt16: UInt32] = [
        36: returnKey, 48: tab, 49: 0x0020, 51: backspace, 53: escape, 117: delete,
        114: 0xFF63, // Help → Insert
        115: 0xFF50, 119: 0xFF57, 116: 0xFF55, 121: 0xFF56, // Home End PgUp PgDn
        123: 0xFF51, 124: 0xFF53, 125: 0xFF54, 126: 0xFF52, // ← → ↓ ↑
        122: 0xFFBE, 120: 0xFFBF, 99: 0xFFC0, 118: 0xFFC1, 96: 0xFFC2, 97: 0xFFC3, // F1–F6
        98: 0xFFC4, 100: 0xFFC5, 101: 0xFFC6, 109: 0xFFC7, 103: 0xFFC8, 111: 0xFFC9, // F7–F12
        105: 0xFFCA, 107: 0xFFCB, 113: 0xFFCC, 106: 0xFFCD, 64: 0xFFCE, 79: 0xFFCF, // F13–F18
        80: 0xFFD0, 90: 0xFFD1, // F19 F20
        76: 0xFF8D, // keypad Enter
        82: 0xFFB0, 83: 0xFFB1, 84: 0xFFB2, 85: 0xFFB3, 86: 0xFFB4, // keypad 0–4
        87: 0xFFB5, 88: 0xFFB6, 89: 0xFFB7, 91: 0xFFB8, 92: 0xFFB9, // keypad 5–9
        65: 0xFFAE, 67: 0xFFAA, 69: 0xFFAB, 75: 0xFFAF, 78: 0xFFAD, 81: 0xFFBD, // . * + / - =
        71: 0xFF7F, // Clear → Num Lock
    ]

    public static func special(keyCode: UInt16) -> UInt32? {
        specialKeys[keyCode]
    }

    /// Keysym for a modifier key's virtual key code.
    public static func modifier(keyCode: UInt16, command: CommandKeyMapping) -> UInt32? {
        switch keyCode {
        case 56: return shiftL
        case 60: return shiftR
        case 59: return controlL
        case 62: return controlR
        case 58: return altL
        case 61: return altR
        case 57: return capsLock
        case 55, 54:
            let left = keyCode == 55
            switch command {
            case .superKey: return left ? superL : superR
            case .control: return left ? controlL : controlR
            case .alt: return left ? altL : altR
            }
        default: return nil
        }
    }

    /// Key events (keysym, down) that type `text`, for "paste as keystrokes". Line breaks become
    /// Return (CRLF counts once). Uppercase ASCII letters are wrapped in Shift, which servers that
    /// already add Shift for the keysym tolerate; other characters rely on the server's keymap.
    public static func typing(_ text: String) -> [(keysym: UInt32, down: Bool)] {
        var events: [(keysym: UInt32, down: Bool)] = []
        var previousCR = false
        for scalar in text.unicodeScalars {
            defer { previousCR = scalar == "\r" }
            if scalar == "\n" && previousCR { continue }
            guard let sym = character(scalar), sym != escape, sym != backspace else { continue }
            let shifted = ("A"..."Z").contains(scalar)
            if shifted { events.append((shiftL, true)) }
            events.append((sym, true))
            events.append((sym, false))
            if shifted { events.append((shiftL, false)) }
        }
        return events
    }

    /// Keysym for a typed character (from `charactersIgnoringModifiers`).
    public static func character(_ scalar: Unicode.Scalar) -> UInt32? {
        let v = scalar.value
        switch v {
        case 0x08, 0x7F: return backspace
        case 0x09: return tab
        case 0x0A, 0x0D: return returnKey
        case 0x1B: return escape
        case 0x20...0x7E, 0xA0...0xFF: return v // Latin-1 maps 1:1
        case 0xF700...0xF8FF: return nil // AppKit function-key private range
        case 0x100...: return 0x0100_0000 | v // Unicode keysyms
        default: return nil
        }
    }
}
