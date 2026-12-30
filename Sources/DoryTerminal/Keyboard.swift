// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A key that was pressed, or something else that the terminal sent.
struct Key: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case text(String), pasted(String), enter, tab, escape, backspace, delete, left, right, up, down, home, end, pageUp, pageDown, background(dark: Bool) }
    var kind: Kind, control = false, alt = false, shift = false
    init(_ kind: Kind, control: Bool = false, alt: Bool = false, shift: Bool = false) { self.kind = kind; self.control = control; self.alt = alt; self.shift = shift }
    static func control(_ c: String) -> Key { Key(.text(c), control: true) }
    static func alt(_ c: String) -> Key { Key(.text(c), alt: true) }
}

/// Takes the bytes of a terminal apart. Keys without a character come as sequences that begin with an escape character, and so do pasted text and the answers to
/// what we ask the terminal.
struct Keyboard {
    private var bytes: [UInt8] = [], searched = 0
    private static let pasteEnd = Array("\u{1B}[201~".utf8)
    /// Whether something has begun that is not complete.
    var isWaiting: Bool { !bytes.isEmpty }

    mutating func read(_ new: some Sequence<UInt8>) -> [Key] {
        bytes += new; var keys: [Key] = [], i = 0
        while i < bytes.count, let (key, n) = next(i) {
            i += n; guard let key else { continue }
            if case .text(let s) = key.kind, !key.control, !key.alt, case .text(let before)? = keys.last?.kind, !keys.last!.control, !keys.last!.alt { keys[keys.count - 1].kind = .text(before + s) } else { keys.append(key) }     // an emoji can have several parts
        }
        bytes.removeFirst(i); searched = i > 0 ? 0 : searched; return keys
    }
    /// Nothing more has come for a moment, so what looked like the beginning of a sequence was a key.
    mutating func idle() -> [Key] {
        guard bytes.first == 0x1B, bytes.count < 3 else { return [] }; defer { bytes = [] }
        return bytes.count == 1 ? [Key(.escape)] : bytes[1] == 0x1B ? [Key(.escape), Key(.escape)] : [.alt(String(decoding: bytes[1...], as: UTF8.self))]
    }

    /// The key at `i` and its length; no key for something that is of no use, nil if there is more to come.
    private mutating func next(_ i: Int) -> (key: Key?, length: Int)? {
        guard i < bytes.count else { return nil }; let b = bytes[i]
        switch b {
        case 0x1B: return escape(i)
        case 0x0D: return (Key(.enter), 1)
        case 0x09: return (Key(.tab), 1)
        case 0x08, 0x7F: return (Key(.backspace), 1)
        case 0..<0x20: return (.control(String(UnicodeScalar(b | 0x40)).lowercased()), 1)                                     // Control and a letter, or one of @ \ ] ^ _
        default:
            let n = b < 0x80 ? 1 : b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : 2; guard i + n <= bytes.count else { return nil }
            let s = String(decoding: bytes[i..<i + n], as: UTF8.self); return s.unicodeScalars.count == 1 && s != "\u{FFFD}" ? (Key(.text(s)), n) : (nil, 1)
        }
    }
    private mutating func escape(_ i: Int) -> (key: Key?, length: Int)? {
        guard i + 1 < bytes.count else { return nil }
        switch bytes[i + 1] {
        case UInt8(ascii: "["): return sequence(i)
        case UInt8(ascii: "O"): return i + 2 < bytes.count ? ((bytes[i + 2] == UInt8(ascii: "M") ? .enter : Keyboard.named(bytes[i + 2])).map { Key($0) }, 3) : nil
        case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"):                                         // a longer message, up to BEL or ESC \
            guard let end = bytes[(i + 2)...].firstIndex(where: { $0 == 0x07 || $0 == 0x1B }) else { return bytes.count - i > 100_000 ? (nil, 2) : nil }
            if bytes[end] == 0x1B, end + 1 == bytes.count { return nil }
            let text = String(decoding: bytes[(i + 2)..<end], as: UTF8.self); return (Keyboard.background(text).map { Key(.background(dark: $0)) }, end - i + (bytes[end] == 0x07 ? 1 : 2))
        default: guard let (key, n) = next(i + 1) else { return nil }; var k = key; k?.alt = true; return (k, n + 1)
        }
    }
    private static func named(_ b: UInt8) -> Key.Kind? { ["A": .up, "B": .down, "C": .right, "D": .left, "H": .home, "F": .end][Character(UnicodeScalar(b))] }
    /// ESC [ numbers letter
    private mutating func sequence(_ i: Int) -> (key: Key?, length: Int)? {
        guard let k = bytes[(i + 2)...].firstIndex(where: { !(0x20...0x3F).contains($0) }) else { return nil }
        let all = String(decoding: bytes[(i + 2)..<k], as: UTF8.self), n = k - i + 1, p = all.split(separator: ";", omittingEmptySubsequences: false).map { $0.split(separator: ":").map { Int($0) ?? 0 } }
        func number(_ k: Int, _ part: Int = 0) -> Int { k < p.count && part < p[k].count ? p[k][part] : 0 }
        let m = max(0, number(1) - 1); func key(_ kind: Key.Kind) -> Key { Key(kind, control: m & 4 != 0, alt: m & 2 != 0, shift: m & 1 != 0) }
        guard number(1, 1) != 3 else { return (nil, n) }                                                                              // a key was let go
        switch (bytes[k], number(0)) {
        case (UInt8(ascii: "Z"), _): return (Key(.tab, shift: true), n)
        case (UInt8(ascii: "~"), 200):
            guard let end = (max(k + 1, searched)..<max(k + 1, searched, bytes.count - 5)).first(where: { bytes[$0] == 0x1B && bytes[$0..<$0 + 6].elementsEqual(Keyboard.pasteEnd) }) else { searched = max(k + 1, bytes.count - 5); return nil }
            return (Key(.pasted(String(decoding: bytes[(k + 1)..<end], as: UTF8.self))), end + 6 - i)
        case (UInt8(ascii: "~"), let x): return (([1: .home, 7: .home, 4: .end, 8: .end, 3: .delete, 5: .pageUp, 6: .pageDown] as [Int: Key.Kind])[x].map(key) ?? (x == 27 ? coded(number(2)).map(key) : nil), n)
        case (UInt8(ascii: "u"), let x): return (coded(x).map(key), n)
        default: return (Keyboard.named(bytes[k]).map(key), n)
        }
    }
    /// A key as the number of its character, which newer terminals send for combinations that had no code before.
    private func coded(_ x: Int) -> Key.Kind? {
        switch x { case 13: .enter; case 9: .tab; case 27: .escape; case 8, 127: .backspace; case 32..<57_344: UnicodeScalar(UInt32(x)).map { .text(String($0)) }; default: nil }
    }
    /// "11;rgb:1e1e/1e1e/2e2e", the colour behind the text.
    private static func background(_ s: String) -> Bool? {
        guard s.hasPrefix("11;rgb") else { return nil }; let c = s.split(separator: ":").last!.split(separator: "/").prefix(3).compactMap { x in Int(x, radix: 16).map { Double($0) / Double((1 << (4 * x.count)) - 1) } }
        return c.count == 3 ? 0.299 * c[0] + 0.587 * c[1] + 0.114 * c[2] < 0.5 : nil
    }
}
