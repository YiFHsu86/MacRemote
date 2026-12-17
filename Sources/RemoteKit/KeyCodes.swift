import Foundation

/// macOS 虚拟键码（Carbon kVK_*）。
public enum SpecialKey: String, CaseIterable, Codable, Sendable {
    case escape, tab, returnKey, delete, forwardDelete, space
    case left, right, down, up, home, end, pageUp, pageDown
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12

    public var keyCode: UInt16 {
        switch self {
        case .escape: 53
        case .tab: 48
        case .returnKey: 36
        case .delete: 51
        case .forwardDelete: 117
        case .space: 49
        case .left: 123
        case .right: 124
        case .down: 125
        case .up: 126
        case .home: 115
        case .end: 119
        case .pageUp: 116
        case .pageDown: 121
        case .f1: 122
        case .f2: 120
        case .f3: 99
        case .f4: 118
        case .f5: 96
        case .f6: 97
        case .f7: 98
        case .f8: 100
        case .f9: 101
        case .f10: 109
        case .f11: 103
        case .f12: 111
        }
    }
}

public enum KeyCodes {
    public static let command: UInt16 = 55
    public static let shift: UInt16 = 56
    public static let option: UInt16 = 58
    public static let control: UInt16 = 59

    private static let unshifted: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
        "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
        "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
        ".": 47, "`": 50, " ": 49,
    ]

    private static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    /// 美式键盘上该字符的键码，以及是否需要按住 Shift。
    public static func keyCode(for ch: Character) -> (code: UInt16, shift: Bool)? {
        if let c = unshifted[ch] { return (c, false) }
        if ch.isUppercase, let lower = ch.lowercased().first, let c = unshifted[lower] { return (c, true) }
        if let base = shifted[ch], let c = unshifted[base] { return (c, true) }
        return nil
    }

    private static let hid: [Int: UInt16] = {
        var m: [Int: UInt16] = [:]
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        for (i, ch) in letters.enumerated() { m[0x04 + i] = unshifted[ch] }
        let digits = Array("1234567890")
        for (i, ch) in digits.enumerated() { m[0x1E + i] = unshifted[ch] }
        let pairs: [(Int, UInt16)] = [
            (0x28, 36), (0x29, 53), (0x2A, 51), (0x2B, 48), (0x2C, 49), (0x2D, 27), (0x2E, 24), (0x2F, 33),
            (0x30, 30), (0x31, 42), (0x33, 41), (0x34, 39), (0x35, 50), (0x36, 43), (0x37, 47), (0x38, 44),
            (0x3A, 122), (0x3B, 120), (0x3C, 99), (0x3D, 118), (0x3E, 96), (0x3F, 97), (0x40, 98), (0x41, 100),
            (0x42, 101), (0x43, 109), (0x44, 103), (0x45, 111),
            (0x4A, 115), (0x4B, 116), (0x4C, 117), (0x4D, 119), (0x4E, 121),
            (0x4F, 124), (0x50, 123), (0x51, 125), (0x52, 126),
        ]
        for (u, c) in pairs { m[u] = c }
        return m
    }()

    /// USB HID 键盘用法码 → macOS 键码（外接键盘）。
    public static func keyCode(hidUsage: Int) -> UInt16? { hid[hidUsage] }
}
