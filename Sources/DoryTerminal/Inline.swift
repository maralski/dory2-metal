// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// What can be inside a paragraph: bold and italic text, code, links and formulas. These are the rules of CommonMark, with GitHub's strikethrough and three
/// exceptions for what a model writes: 2*3*4 and x**2 are arithmetic, bold text may touch Chinese letters, and \( … \), \[ … \], $ … $ and $$ … $$ are LaTeX.
struct Inline {
    /// Asterisks, underscores or tildes in a row: which cells are left of them, and whether they can begin or end something.
    private struct Run { let mark: Character, length: Int; var cells: Range<Int>, opens: Bool, closes: Bool }
    private var s: [Character], i = 0, out: Line = [], runs: [Run] = [], brackets: [(at: Int, runs: Int, image: Bool)] = []
    private let style: Style, live: Bool

    /// With `live`, the text goes on: what has begun will probably be closed, so it already looks like that. Lines stay separated by "\n".
    static func cells(_ text: some StringProtocol, _ style: Style = [], live: Bool = false) -> Line {
        var p = Inline(text, style, live); p.read(); return p.out.filter { !$0.style.contains(.gone) }
    }
    private init(_ text: some StringProtocol, _ style: Style, _ live: Bool) {
        s = Array(text); self.style = style; self.live = live
        if live { while let c = s.last, "*_~\\".contains(c) { s.removeLast() } }                               // what these are is only clear from what follows
    }
    private func at(_ k: Int) -> Character? { s.indices.contains(k) ? s[k] : nil }
    private mutating func put(_ c: Character) { out.append(Cell(c, style)) }

    private mutating func read() {
        while let c = at(i) {
            let next = at(i + 1)
            switch c {
            case "\\":
                if next == "(", let end = find("\\)", from: i + 2) { formula(i + 2..<end, to: end + 2) } else if next == "[", let end = find("\\]", from: i + 2) { formula(i + 2..<end, to: end + 2, apart: true) }
                else if let next, Inline.isMark(next), next.isASCII { put(next); i += 2 } else { if next != "\n" { put(c) }; i += 1 }
            case "$":
                if next == "$", let end = find("$$", from: i + 2) { formula(i + 2..<end, to: end + 2, apart: true) } else if let end = dollar() { formula(i + 1..<end, to: end + 1) } else { put(c); i += 1 }
            case "`": code()
            case "*", "_", "~": marks(c)
            case "[": brackets.append((out.count, runs.count, false)); put(c); i += 1
            case "!" where next == "[": brackets.append((out.count, runs.count, true)); put(c); put("["); i += 2
            case "]": i += 1; link()
            case "<": tag()
            case "&": entity()
            case "\n": newline(); i += 1
            default: out += Line(String(c), style); i += 1
            }
        }
        pair(from: 0)
    }
    /// Where the text goes on in a new line. A model does not wrap its lines, so a line break in a paragraph means something and stays, unlike in CommonMark.
    private mutating func newline() { while let l = out.last, l.isSpace { out.removeLast() }; put("\n") }

    // MARK: - bold, italic and struck out

    static func isMark(_ c: Character) -> Bool { c.isPunctuation || c.isSymbol }
    private mutating func marks(_ c: Character) {
        var n = 1; while at(i + n) == c { n += 1 }
        let a = at(i - 1) ?? "\n", b = at(i + n) ?? "\n"
        let left = !b.isWhitespace && (!Inline.isMark(b) || a.isWhitespace || Inline.isMark(a) || a.isWideLetter), right = !a.isWhitespace && (!Inline.isMark(a) || b.isWhitespace || Inline.isMark(b) || b.isWideLetter)
        var r = Run(mark: c, length: n, cells: out.count..<out.count + n, opens: left, closes: right)
        if c == "_" { r.opens = left && (!right || Inline.isMark(a)); r.closes = right && (!left || Inline.isMark(b)) }
        if c == "~", n != 2 { r.opens = false; r.closes = false }
        if c == "*", n < 3, (a.isLetter || a.isNumber || a == ")" || a == "]") && !a.isWideLetter, (b.isLetter || b.isNumber || b == "(" || b == "[") && !b.isWideLetter, n == 1 || a.isNumber || b.isNumber { r.opens = false; r.closes = false }
        runs.append(r); for _ in 0..<n { put(c) }; i += n
    }
    /// Finds what belongs together among the runs from `first` on, and forgets them.
    private mutating func pair(from first: Int) {
        var k = first, searched: [String: Int] = [:]
        func look(_ r: Run, _ n: Int) -> Style { r.mark == "~" ? .strike : n == 2 ? .bold : .italic }
        while k < runs.count {
            let c = runs[k]; guard c.closes, !c.cells.isEmpty else { k += 1; continue }
            let kind = "\(c.mark)\(c.length % 3)\(c.opens)"; var o = k - 1; let floor = max(first, searched[kind] ?? first)
            while o >= floor {
                let x = runs[o]; if x.mark == c.mark, x.opens, !x.cells.isEmpty, !((x.closes || c.opens) && (x.length + c.length) % 3 == 0 && (x.length % 3 != 0 || c.length % 3 != 0)) { break }
                o -= 1
            }
            if o < floor { searched[kind] = k; if !c.opens { runs[k].closes = false }; k += 1; continue }
            let x = runs[o], n = min(2, x.cells.count, c.cells.count), a = x.cells.upperBound, b = c.cells.lowerBound
            for j in a..<b { out[j].style.formUnion(look(c, n)) }; for j in Array(a - n..<a) + Array(b..<b + n) { out[j].style.insert(.gone) }
            runs[o].cells = x.cells.lowerBound..<a - n; runs[k].cells = b + n..<c.cells.upperBound
            for j in o + 1..<k { runs[j].opens = false; runs[j].closes = false }
        }
        if live, first == 0 {
            for r in runs where r.opens && !r.cells.isEmpty {
                for j in r.cells { out[j].style.insert(.gone) }; for j in r.cells.upperBound..<out.count { out[j].style.formUnion(r.cells.count > 2 ? [.bold, .italic] : look(r, r.cells.count)) }
            }
        }
        runs.removeSubrange(first...)
    }

    // MARK: - code, formulas, links

    private func find(_ mark: String, from: Int) -> Int? {
        let m = Array(mark); var k = from; while k + m.count <= s.count { if s[k] == m[0], s[k + 1] == m[1] { return k }; k += s[k] == "\\" ? 2 : 1 }
        return live ? s.count : nil
    }
    /// The end of $ … $. "$5 and $10" is none: there is no space after the first $ and before the last one, and no letter or digit next to them outside.
    private func dollar() -> Int? {
        func word(_ c: Character?) -> Bool { c.map { $0.isLetter || $0.isNumber } ?? false }
        guard let next = at(i + 1), !next.isWhitespace, next != "$", !word(at(i - 1)) else { return nil }; var k = i + 1
        while let c = at(k), c != "$", c != "\n" { k += c == "\\" ? 2 : 1 }
        return at(k) == "$" && !s[k - 1].isWhitespace && !word(at(k + 1)) ? k : nil
    }
    private mutating func formula(_ r: Range<Int>, to end: Int, apart: Bool = false) {
        var text = String(s[r]); i = min(end, s.count); if live, i == s.count { while let c = text.last, c.isLetter, let k = text.lastIndex(of: "\\"), text[text.index(after: k)...].allSatisfy(\.isLetter) { text = String(text[..<k]) } }
        let x = Maths.cells(text, style); guard apart else { out += x; return }
        if let l = out.last(where: { !$0.isSpace }), l.c != "\n" { newline() }
        for (k, line) in x.split(whereSeparator: { $0.c == "\n" }).enumerated() { if k > 0 { put("\n") }; out += Line("  ", style) + line }
        while at(i) == " " { i += 1 }; if let c = at(i), c != "\n" { put("\n") }
    }
    private mutating func code() {
        var n = 1; while at(i + n) == "`" { n += 1 }; var k = i + n, end: Int?
        while k < s.count { var m = 0; while at(k + m) == "`" { m += 1 }; if m == n { end = k; break }; k += max(m, 1) }
        guard let end = end ?? (live ? s.count : nil) else { for _ in 0..<n { put("`") }; i += n; return }
        var t = s[i + n..<end].map { $0 == "\n" ? " " : $0 }; if t.count > 1, t.first == " ", t.last == " ", t.contains(where: { $0 != " " }) { t = Array(t.dropFirst().dropLast()) }
        out += Line(String(t), style.union(.cyan)); i = min(end + n, s.count)
    }
    private mutating func link() {
        guard let b = brackets.popLast() else { return put("]") }
        guard at(i) == "(", let (address, end) = target(from: i + 1) else { return put("]") }
        let first = b.at + (b.image ? 2 : 1); for k in b.at..<first { out[k].style.insert(.gone) }
        pair(from: b.runs); for k in first..<out.count { out[k].style.insert(.underline) }
        if !address.isEmpty, address != out[first...].filter({ !$0.style.contains(.gone) }).string { out += Line(" (\(address))", style.union(.dim)) }
        i = end; if !b.image { brackets.removeAll { !$0.image } }                                                      // there are no links in links
    }
    /// The address in ](address "title"), and where the text goes on.
    private func target(from start: Int) -> (String, Int)? {
        var k = start, address = "", depth = 0; func skip() { while let c = at(k), c.isWhitespace { k += 1 } }; let unfinished = { live && k >= s.count ? (address, s.count) : nil }
        skip()
        if at(k) == "<" { k += 1; while let c = at(k), c != ">", c != "\n" { address.append(c); k += 1 }; guard at(k) == ">" else { return unfinished() }; k += 1 }
        else {
            while let c = at(k), !c.isWhitespace, c != ")" || depth > 0 {
                if c == "\\", let n = at(k + 1), n.isASCII, Inline.isMark(n) { address.append(n); k += 2; continue }
                depth += c == "(" ? 1 : c == ")" ? -1 : 0; address.append(c); k += 1
            }
            if depth > 0 { return unfinished() }
        }
        skip()
        if let c = at(k), let close = ["\"": "\"", "'": "'", "(": ")"][c].map(Character.init) { k += 1; while let c = at(k), c != close { k += c == "\\" ? 2 : 1 }; k += 1; skip() }
        return at(k) == ")" ? (address, k + 1) : unfinished()
    }
    /// <https://…> is a link and <br> a line break. Other tags are shown as they are.
    private mutating func tag() {
        guard let end = s[i...].firstIndex(where: { $0 == ">" || $0 == "\n" }), s[end] == ">" else { put("<"); i += 1; return }
        let inner = String(s[i + 1..<end]), name = inner.drop { $0 == "/" }.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }, rest = inner.drop { $0 == "/" }.dropFirst(name.count)
        if name.lowercased() == "br", rest.allSatisfy({ $0 == " " || $0 == "/" }) { newline(); i = end + 1; if at(i) == "\n" { i += 1 } }
        else if !inner.contains(where: \.isWhitespace), name.first?.isLetter == true, rest.first == ":" && name.count > 1 || inner.contains("@") && inner.first != "/" { out += Line(inner, style.union(.underline)); i = end + 1 }
        else if name.first?.isLetter == true, rest.isEmpty || rest.first == " " || rest == "/" { out += Line("<\(inner)>", style); i = end + 1 }
        else { put("<"); i += 1 }
    }
    private static let entities: [String: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}", "copy": "©", "reg": "®", "trade": "™", "hellip": "…", "mdash": "—", "ndash": "–", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
        "bull": "•", "middot": "·", "times": "×", "divide": "÷", "deg": "°", "plusmn": "±", "rarr": "→", "larr": "←", "uarr": "↑", "darr": "↓", "rArr": "⇒", "ne": "≠", "le": "≤", "ge": "≥", "infin": "∞", "euro": "€", "pound": "£", "yen": "¥", "sect": "§", "check": "✓"]
    private mutating func entity() {
        if let end = s[i...].prefix(12).firstIndex(of: ";") {
            let name = String(s[i + 1..<end]), number = name.hasPrefix("#x") || name.hasPrefix("#X") ? UInt32(name.dropFirst(2), radix: 16) : name.hasPrefix("#") ? UInt32(name.dropFirst()) : nil
            if let t = Inline.entities[name] ?? number.flatMap(Unicode.Scalar.init).map({ String($0) }) { out += Line(t, style); i = end + 1; return }
        }
        put("&"); i += 1
    }
}
