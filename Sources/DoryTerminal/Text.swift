// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// How a character looks. The colours are the terminal's own, so they suit the theme that its owner has chosen.
struct Style: OptionSet, Hashable, Sendable {
    let rawValue: UInt16
    init(rawValue: UInt16) { self.rawValue = rawValue }
    private init(bit: Int) { rawValue = 1 << bit }
    static let bold = Style(bit: 0), dim = Style(bit: 1), italic = Style(bit: 2), underline = Style(bit: 3), strike = Style(bit: 4)
    static let red = Style(bit: 5), green = Style(bit: 6), yellow = Style(bit: 7), magenta = Style(bit: 8), cyan = Style(bit: 9)
    /// A patch of grey behind the text. Which grey depends on whether the terminal is dark or light; without knowing that, there is none.
    static let shade = Style(bit: 10)
    /// A mark that has done its work, such as the asterisks around bold text. It is taken out in the end.
    static let gone = Style(bit: 15)
    private static let codes: [(Style, String)] = [(.bold, "1"), (.dim, "2"), (.italic, "3"), (.underline, "4"), (.strike, "9"), (.red, "31"), (.green, "32"), (.yellow, "33"), (.magenta, "35"), (.cyan, "36")]
    /// The escape sequence that switches to this style from any other.
    func sequence(dark: Bool?) -> String {
        var all = ["0"] + Style.codes.filter { contains($0.0) }.map(\.1); if contains(.shade), let dark { all.append(dark ? "48;5;237" : "48;5;254") }
        return "\u{1B}[" + all.joined(separator: ";") + "m"
    }
}

struct Cell: Equatable, Sendable {
    var c: Character, style: Style
    init(_ c: Character, _ style: Style = []) { self.c = c; self.style = style }
    var isSpace: Bool { c == " " }
    var columns: Int { c.columns }
}
/// A line of the terminal, or of a text that is still to be wrapped.
typealias Line = [Cell]

extension Character {
    /// The columns it takes: two for Chinese, Japanese, Korean and emoji, none for one that only changes its neighbour.
    var columns: Int {
        if let a = asciiValue { return a < 32 || a == 127 ? 0 : 1 }
        let u = unicodeScalars.first!; if u.properties.isEmojiPresentation || unicodeScalars.contains(where: { $0.value == 0xFE0F }) { return 2 }
        switch u.value {
        case 0x1100...0x115F, 0x2329...0x232A, 0x2E80...0x303E, 0x3041...0xA4CF, 0xA960...0xA97F, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE10...0xFE19, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6,
             0x16FE0...0x18DFF, 0x1AFF0...0x1B2FF, 0x1F200...0x1F265, 0x20000...0x3FFFD: return 2
        default: break
        }
        switch u.properties.generalCategory { case .nonspacingMark, .enclosingMark, .format: return 0; default: return 1 }
    }
    /// A letter of a script that is written without spaces.
    var isWideLetter: Bool { !isASCII && isLetter && columns == 2 }
}

extension [Cell] {
    /// Nothing that could give the terminal orders gets in: the text comes from the model, or from wherever somebody copied it.
    init(_ s: some StringProtocol, _ style: Style = []) {
        self = []; reserveCapacity(s.utf8.count)
        for c in s {
            if c.isNewline { append(Cell("\n", style)) } else if c == "\t" { self += [Cell](repeating: Cell(" ", style), count: 4) }
            else if c.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control }) { append(Cell(c, style)) }
        }
    }
    static func spaces(_ n: Int) -> Line { Line(repeating: Cell(" "), count: Swift.max(0, n)) }
    var columns: Int { reduce(0) { $0 + $1.columns } }
    var string: String { String(map(\.c)) }
    /// The rows it fills in a terminal, which starts a new one where the next character does not fit.
    func rows(_ width: Int) -> Int { end(width).row + 1 }
    /// Where the text ends in a terminal of this width: in its first row, 0, or a later one, and after how many columns.
    func end(_ width: Int) -> (row: Int, column: Int) {
        var row = 0, at = 0; for cell in self { let w = cell.columns; if at + w > width { row += 1; at = 0 }; at += w }; return (row, at)
    }
    func adding(_ style: Style) -> Line { map { Cell($0.c, $0.style.union(style)) } }
    func trimmingEnd() -> Line { var n = count; while n > 0, self[n - 1].isSpace, !self[n - 1].style.contains(.shade) { n -= 1 }; return Array(prefix(n)) }
    /// Cut off after so many columns, with a sign that there was more.
    func cut(_ width: Int) -> Line {
        guard columns > width else { return self }; var at = 0
        return Line(prefix { at += $0.columns; return at < width }) + [Cell("…", .dim)]
    }

    /// Where to break it so that no row is wider than `width`: after spaces, inside words like "man-in-the-middle", between Chinese characters, and
    /// inside a word only if that alone is too long. Every cell belongs to a row; the spaces at its end may reach beyond the edge.
    func breaks(_ width: Int) -> [Range<Int>] {
        var rows: [Range<Int>] = [], start = 0, end = 0, at = 0; let width = Swift.max(1, width)                     // `end`: the last place for a break
        for i in indices {
            let c = self[i].c, w = c.columns
            if c == " " { at += 1; end = i + 1; continue }
            if i > start, w == 2, canBreak(before: i) { end = i }
            while at + w > width, i > start { let cut = end > start ? end : i; rows.append(start..<cut); start = cut; at = Line(self[start..<i]).columns }
            at += w
            if w == 2 && c.isWideLetter && i + 1 < count && canBreak(before: i + 1) || c == "-" && i > start && i + 1 < count && self[i - 1].c.isLetter && self[i + 1].c.isLetter && !self[i].style.contains(.cyan) { end = i + 1 }
        }
        return rows + [start..<count]
    }
    /// What closes a sentence or a bracket does not start a row, and what opens one does not end it.
    private func canBreak(before i: Int) -> Bool { !"、。，．・：；？！）」』】〉》〕］｝”’…ー々ぁぃぅぇぉっゃゅょァィゥェォッャュョ%),.:;?!]}".contains(self[i].c) && (i == 0 || !"（「『【〈《〔［｛“‘([{".contains(self[i - 1].c)) }
    func wrapped(_ width: Int) -> [Line] { breaks(width).map { Line(self[$0]).trimmingEnd() } }
}
