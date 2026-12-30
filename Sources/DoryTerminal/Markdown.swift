// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Markdown as lines for a terminal, while it is still being written.
///
/// It reads line by line. What a line says about the ones before it is known soon after, so lines are finished early: a paragraph when it ends, a line of code at
/// once, a table with its last row. `open` shows the rest as it looks so far. The rules are CommonMark's with GitHub's tables and task lists, only less strict where
/// models are careless: lists are nested if they look like it, and code in a list may stand further left than it should.
struct Markdown {
    var width: Int
    /// A quote, or an item of a list. `mark` is what stands before its first line, `indent` how far its text is moved to the right in the source.
    private struct Box { var mark: Line, quote = false, column = 0, indent = 0, shown = false }
    private enum Leaf { case none, paragraph([Substring]), table([Substring], [Table.Side], [[Substring]]), code(Character, Int, indent: Int) }
    private var boxes: [Box] = [], leaf = Leaf.none, rest = "", out: [Line] = [], live = false
    private var blank = false, apart = false, begun = false, indented = false          // an empty line came, the last block wants one after it, there was a block, it is code without marks
    private var item: (depth: Int, kind: Character, number: Int, shown: Int)?          // the last item of a list with numbers
    private var gap: Line?                                                             // the empty line before the next one, if there will be a next one
    init(width: Int) { self.width = width }

    mutating func add(_ s: some StringProtocol) {
        var text = rest + s; let isHalf = text.last == "\r"; if isHalf { text.removeLast() }                                     // the other half of the line break can come with the next piece
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline); rest = String(lines.removeLast()) + (isHalf ? "\r" : ""); for l in lines { read(l) }
    }
    private var lastLine: Substring { rest.last == "\r" ? rest.dropLast() : rest[...] }
    /// The text is complete.
    mutating func end() { if !rest.allSatisfy(\.isWhitespace) { read(lastLine) }; rest = ""; close(); leave(0) }
    /// The lines that have been finished since the last time.
    mutating func finished() -> [Line] { defer { out = [] }; return out }
    /// How the part looks that can still change.
    func open() -> [Line] {
        var m = self; m.out = []; m.live = true; let t = rest.drop { $0 == " " || $0 == "\t" }
        // A row of a table comes as a whole. Of marks alone, nobody can tell yet what they will be.
        let unclear = switch leaf { case .table: true; case .code(let c, _, _): t.allSatisfy { $0 == c }; default: t.first == "|" || t.allSatisfy { "*-+_=~`#>|.) ".contains($0) || $0.isASCII && $0.isNumber } }
        if !unclear { m.read(lastLine) }; m.close(); m.leave(0); return m.out
    }

    // MARK: - what kind of line it is

    private mutating func read(_ line: Substring) {
        var s = Markdown.withoutTabs(line), depth = 0; var spaces: Int { s.prefix { $0 == " " }.count }; var empty: Bool { s.allSatisfy { $0 == " " } }
        let coding = if case .code = leaf { true } else { false }
        // which quotes and items go on
        for b in boxes {
            let n = spaces
            if b.quote { guard n < 4, s.dropFirst(n).first == ">" else { break }; s = s.dropFirst(n + 1); if s.first == " " { s = s.dropFirst() } }
            else if empty || n >= b.indent || coding { s = s.dropFirst(min(n, b.indent)) }
            else if n >= b.column + 2, marker(s.dropFirst(n)) != nil { s = s.dropFirst(n) }                       // further right than its parent, if not far enough
            else { break }
            depth += 1
        }
        if depth == boxes.count {
            if case .code(let c, let n, let indent) = leaf {
                let t = s.dropFirst(spaces); if spaces < 4, t.prefix(while: { $0 == c }).count >= n, t.drop(while: { $0 == c }).allSatisfy({ $0 == " " }) { leaf = .none } else { put(code(s.dropFirst(min(spaces, indent)))) }
                return
            }
            if case .paragraph(let lines) = leaf, !empty, Markdown.inFormula(lines) { leaf = .paragraph(lines + [s]); return }
        } else {
            if case .paragraph(let lines) = leaf, !empty, !starts(s.dropFirst(spaces)) { leaf = .paragraph(lines + [s.dropFirst(spaces)]); return }        // a paragraph may go on without the > or the spaces
            close(); leave(depth)
        }
        // quotes and items that begin here
        while spaces < 4 {
            let n = spaces, t = s.dropFirst(n), inText = if case .paragraph = leaf { true } else { false }
            if t.first == ">" { close(); boxes.append(Box(mark: Line("▎ ", .dim), quote: true)); s = t.dropFirst(); if s.first == " " { s = s.dropFirst() }; continue }
            guard let m = marker(t), !Markdown.isRule(t), !inText || (m.number ?? 1) == 1 && !m.empty else { break }
            close(); s = t.dropFirst(m.length); let gap = m.empty || spaces > 4 ? 1 : spaces; s = s.dropFirst(gap)
            var mark = ["• ", "◦ ", "▪ "][min(2, boxes.filter { !$0.quote && $0.mark.first?.c.isNumber != true }.count)]
            if let n = m.number { let again = item.map { $0.depth == boxes.count && $0.kind == m.kind && $0.number == n } ?? false, shown = again ? item!.shown + 1 : n; item = (boxes.count, m.kind, n, shown); mark = "\(shown)\(m.kind) " }
            if let task = ["[ ] ": "☐ ", "[x] ": "☑ ", "[X] ": "☑ "][s.prefix(4)] { mark = m.number == nil ? task : mark + task; s = s.dropFirst(4) }
            boxes.append(Box(mark: Line(mark), column: n, indent: n + m.length + gap))
        }
        let t = s.dropFirst(spaces); if empty { close(); blank = true; return }
        if let i = item, i.depth >= boxes.count { item = nil }                                                                  // something else than an item: the next list counts anew
        if case .paragraph(let lines) = leaf {
            if t.allSatisfy({ $0 == "=" }) || lines.count == 1 && t.allSatisfy({ $0 == "-" }) && t.count > 1, spaces < 4, !lines.last!.contains("|") { leaf = .none; heading(lines.joined(separator: "\n")[...], t.first == "=" ? 1 : 2); return }
            if let sides = Markdown.sides(t), lines.last!.contains("|") { let head = Markdown.cells(lines.last!); leaf = lines.count > 1 ? .paragraph(lines.dropLast()) : .none; close(); leaf = .table(head, head.indices.map { $0 < sides.count ? sides[$0] : .left }, []); return }
        } else if spaces > 3, !live || !t.isEmpty { close(); if !indented || blank { begin(apart: true) }; indented = true; put(code(s.dropFirst(4))); return }
        if spaces < 4 {
            if let c = t.first, "`~".contains(c), case let n = t.prefix(while: { $0 == c }).count, n > 2, c == "~" || !t.dropFirst(n).contains("`") { let indent = spaces; close(); begin(apart: true); leaf = .code(c, n, indent: indent); return }
            if t.first == "#", case let n = t.prefix(while: { $0 == "#" }).count, n < 7, t.count == n || t.dropFirst(n).first == " " {
                var h = Substring(t.dropFirst(n).trimmingCharacters(in: .whitespaces)); let end = h.reversed().prefix { $0 == "#" }.count; if end == h.count || h.dropLast(end).last == " " { h = Substring(h.dropLast(end).trimmingCharacters(in: .whitespaces)) }
                close(); heading(h, n); return
            }
            if Markdown.isRule(t) { close(); begin(apart: true); put(Line(String(repeating: "─", count: min(room, 40)), .dim)); return }
        }
        if case .table(let head, let sides, let rows) = leaf { if t.contains("|") { leaf = .table(head, sides, rows + [Markdown.cells(t)]); return }; close() }
        if case .paragraph(let lines) = leaf { leaf = .paragraph(lines + [boxes.isEmpty ? s : t]) } else { leaf = .paragraph([boxes.isEmpty ? s : t]) }
    }

    private static func withoutTabs(_ s: Substring) -> Substring {
        guard s.contains("\t") else { return s }; var out = "", n = 0
        for c in s { if c == "\t" { let k = 4 - n % 4; out += String(repeating: " ", count: k); n += k } else { out.append(c); n += 1 } }; return out[...]
    }
    /// The mark of an item: "-", "*" or "+", or a number with "." or ")".
    private func marker(_ s: Substring) -> (kind: Character, number: Int?, length: Int, empty: Bool)? {
        let digits = s.prefix(10).prefix { $0.isASCII && $0.isNumber }, rest = s.dropFirst(digits.count + 1)
        guard let kind = s.dropFirst(digits.count).first, digits.isEmpty ? "-*+".contains(kind) : digits.count < 10 && ".)".contains(kind), rest.isEmpty || rest.first == " " else { return nil }
        return (kind, Int(digits), digits.count + 1, rest.allSatisfy { $0 == " " })
    }
    private static func isRule(_ s: Substring) -> Bool { let t = s.filter { $0 != " " }; return t.count > 2 && "-*_".contains(t.first!) && t.allSatisfy { $0 == t.first } }
    /// Whether a line cannot be the next one of a paragraph.
    private func starts(_ t: Substring) -> Bool {
        if let m = marker(t) { return !m.empty && (m.number ?? 1) == 1 || !boxes.isEmpty }
        return t.first == ">" || t.hasPrefix("```") || t.hasPrefix("~~~") || Markdown.isRule(t) || t.first == "#" && t.drop { $0 == "#" }.first == " "
    }
    /// In the lines of a formula, "- 3" is no list.
    private static func inFormula(_ lines: [Substring]) -> Bool {
        guard lines.contains(where: { $0.contains("\\[") || $0.contains("$$") }) else { return false }
        let t = lines.joined(separator: "\n"); func n(_ m: String) -> Int { t.components(separatedBy: m).count - 1 }; return n("\\[") > n("\\]") || n("$$") % 2 == 1
    }

    // MARK: - tables

    private static func sides(_ s: Substring) -> [Table.Side]? {
        guard s.contains("-"), s.contains("|"), s.allSatisfy({ "|:- ".contains($0) }) else { return nil }
        let c = cells(s); return c.allSatisfy { $0.contains("-") && !$0.contains(" ") } ? c.map { $0.hasSuffix(":") ? $0.hasPrefix(":") ? .middle : .right : .left } : nil
    }
    /// \| is no border, and neither is a | in `code`.
    private static func cells(_ row: Substring) -> [Substring] {
        let s = Array(row.trimmingCharacters(in: .whitespaces)); var all = [""], i = 0
        while i < s.count {
            if s[i] == "\\", i + 1 < s.count, s[i + 1] == "|" { all[all.count - 1] += "|"; i += 2; continue }
            if s[i] == "|" { all.append(""); i += 1; continue }
            var n = 0; while i + n < s.count, s[i + n] == "`" { n += 1 }; var end = i + max(n, 1)
            if n > 0 { var k = i + n; while k < s.count { var m = 0; while k + m < s.count, s[k + m] == "`" { m += 1 }; if m == n { end = k + n; break }; k += max(m, 1) } }
            all[all.count - 1] += String(s[i..<end]).replacingOccurrences(of: "\\|", with: "|"); i = end
        }
        if all.count > 1, all.first!.allSatisfy(\.isWhitespace) { all.removeFirst() }; if all.count > 1, all.last!.allSatisfy(\.isWhitespace) { all.removeLast() }
        return all.map { Substring($0.trimmingCharacters(in: .whitespaces)) }
    }

    // MARK: - finishing

    private var room: Int { max(8, width - boxes.reduce(0) { $0 + $1.mark.count }) }
    private var style: Style { boxes.contains(where: \.quote) ? .italic : [] }

    /// Before a block: an empty line, if there was one in the source or if either neighbour needs it to stand out.
    private mutating func begin(apart now: Bool) {
        gap = begun && (blank || apart || now) ? boxes.prefix { $0.shown }.flatMap { $0.quote ? $0.mark : Line.spaces($0.mark.count) }.trimmingEnd() : nil
        blank = false; apart = now; indented = false
    }
    /// A line with what stands before it: the bar of a quote, the mark of an item in its first line and spaces in the others.
    private mutating func put(_ line: Line) {
        if let gap { out.append(gap) }; gap = nil; begun = true
        out.append((boxes.flatMap { $0.quote || !$0.shown ? $0.mark : Line.spaces($0.mark.count) } + line).trimmingEnd()); for i in boxes.indices { boxes[i].shown = true }
    }
    /// Lines that are too long go on below their own beginning.
    private mutating func put(text: Line) {
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: { $0.c == "\n" }) { let n = min(room / 2, line.prefix { $0.isSpace }.count); for part in Line(line.dropFirst(n)).wrapped(room - n) { put(Line.spaces(n) + part) } }
    }
    /// Code is not wrapped, so that it can be copied; the terminal does that itself.
    private func code(_ s: Substring) -> Line { Line(s, .cyan) }
    private mutating func heading(_ s: Substring, _ level: Int) { begin(apart: true); put(text: Inline.cells(s, level == 1 ? [.bold, .underline] : .bold, live: live)) }
    /// Ends the paragraph, the table or the code.
    private mutating func close() {
        defer { leaf = .none }
        switch leaf {
        case .none, .code: break
        case .paragraph(let lines):
            if live, lines.last!.first == "|", !lines.last!.dropFirst().isEmpty { if lines.count > 1 { leaf = .paragraph(lines.dropLast()); close() }; let head = Markdown.cells(lines.last!); leaf = .table(head, head.map { _ in .left }, []); return close() }      // probably the head of one
            begin(apart: false); put(text: Inline.cells(lines.joined(separator: "\n"), style, live: live))
        case .table(let head, let sides, let rows):
            begin(apart: true); let n = head.count
            let body = rows.map { r in (0..<n).map { k in Inline.cells(k == n - 1 ? r.dropFirst(k).joined(separator: " | ") : k < r.count ? String(r[k]) : "", style) } }
            for line in Table(head: head.map { Inline.cells($0, style.union(.bold)) }, sides: sides, rows: body).lines(room) { put(line) }
        }
    }
    /// Ends the inner quotes and items. One without any text has not been shown yet.
    private mutating func leave(_ depth: Int) { while boxes.count > depth { if !boxes.last!.shown, !boxes.last!.quote { begin(apart: false); put([]) }; boxes.removeLast() } }
}
