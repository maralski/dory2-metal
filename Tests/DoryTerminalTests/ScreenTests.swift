// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import DoryTerminal

/// A small terminal, to see what the escape sequences do. Like most real ones it breaks long lines anew when the window becomes wider or narrower.
struct Glass {
    private struct Row { var cells: [Character] = [], goesOn = false }                                     // after a wide character comes an empty one, "\0"
    private(set) var width: Int, height: Int, isCursorHidden = false, unknown: [String] = []
    private var rows = [Row()], top = 0, y = 0, x = 0
    init(_ width: Int, _ height: Int) { self.width = width; self.height = height }

    /// The lines as they were written, however many rows they take. Empty ones at the end do not count.
    var lines: [String] {
        var all: [String] = [], goesOn = false; for r in rows { let s = String(r.cells.filter { $0 != "\0" }); if goesOn { all[all.count - 1] += s } else { all.append(s) }; goesOn = r.goesOn }
        all = all.map { String($0.reversed().drop { $0 == " " }.reversed()) }; while all.last == "" { all.removeLast() }; return all
    }
    /// The line with the cursor, and how many columns are before it.
    var cursor: (line: Int, column: Int) { var line = 0, first = 0; for i in 0..<y { if !rows[i].goesOn { line += 1; first = i + 1 } }; return (line, (y - first) * width + x) }
    var rowsBelowTop: Int { rows.count - top }

    mutating func feed(_ s: String) {
        var rest = Substring(s)
        while let c = rest.first {
            if c == "\u{1B}" {
                let end = rest.dropFirst(2).firstIndex { $0.isLetter }!, code = rest[rest.index(rest.startIndex, offsetBy: 2)..<end], n = Int(code) ?? 1
                switch rest[end] {
                case "A": y = max(top, y - n); x = min(x, width - 1)
                case "B": y = min(rows.count - 1, y + n); x = min(x, width - 1)
                case "G": x = n - 1
                case "J" where code == "2": rows = Array(repeating: Row(), count: y - top + 1); y -= top; top = 0          // from here on, it is only about what comes next
                case "H": y = top; x = 0; while rows.count > y + 1, rows.last!.cells.isEmpty { rows.removeLast() }
                case "J": rows.removeSubrange((y + 1)...); erase()
                case "K": erase()
                case "m": break
                case "h", "l": if code == "?25" { isCursorHidden = rest[end] == "l" } else if code != "?2026" { unknown.append(String(rest[...end])) }
                default: unknown.append(String(rest[...end]))
                }
                rest = rest[rest.index(after: end)...]; continue
            }
            rest = rest.dropFirst()
            switch c {
            case "\r": x = 0
            case "\n", "\r\n": x = 0; y += 1; if y == rows.count { rows.append(Row()); top = max(top, rows.count - height) }
            default:
                let w = c.columns; if x + w > width { rows[y].goesOn = true; y += 1; x = 0; if y == rows.count { rows.append(Row()); top = max(top, rows.count - height) } }
                while rows[y].cells.count < x + w { rows[y].cells.append(" ") }; rows[y].cells[x] = c; if w == 2 { rows[y].cells[x + 1] = "\0" }; x += w
            }
        }
    }
    private mutating func erase() { x = min(x, width - 1); rows[y].cells = Array(rows[y].cells.prefix(x)); rows[y].goesOn = false }
    mutating func resize(_ w: Int, _ h: Int) {
        let (line, column) = cursor; var all: [[Character]] = [], goesOn = false; for r in rows { if goesOn { all[all.count - 1] += r.cells } else { all.append(r.cells) }; goesOn = r.goesOn }
        width = w; height = h; rows = []
        for (i, l) in all.enumerated() {
            var l = l; if i == line { while l.count < column { l.append(" ") } }; let first = rows.count; var row = Row()
            for (k, c) in l.enumerated() where c != "\0" { let wide = k + 1 < l.count && l[k + 1] == "\0"; if row.cells.count + (wide ? 2 : 1) > w { row.goesOn = true; rows.append(row); row = Row() }; row.cells += wide ? [c, "\0"] : [c] }
            rows.append(row); if i == line { y = first + column / w; x = column % w; while y >= rows.count { rows.append(Row()) } }
        }
        top = max(0, rows.count - h)
    }
}

@Suite struct ScreenTests {
    @Test func writesOnlyWhatChanged() {
        var s = Screen(), g = Glass(80, 24); g.feed(s.show([Line("hello")], [Line("one"), Line("> two")], cursor: (1, 5))); #expect(g.lines == ["hello", "one", "> two"]); #expect(g.cursor == (2, 5)); #expect(!g.isCursorHidden)
        let step = s.show([], [Line("one"), Line("> two!")], cursor: (1, 6)); g.feed(step); #expect(g.lines == ["hello", "one", "> two!"]); #expect(!step.contains("one")); #expect(s.show([], [Line("one"), Line("> two!")], cursor: (1, 6)) == "")
        g.feed(s.show([Line("one")], [Line("> ")], cursor: (0, 2))); #expect(g.lines == ["hello", "one", ">"]); #expect(g.cursor == (2, 2)); g.feed(s.show()); #expect(g.lines == ["hello", "one"]); #expect(g.cursor == (2, 0)); #expect(!g.isCursorHidden); #expect(g.unknown == [])
    }
    @Test func stylesEndWithTheLine() { let s = Screen(); #expect(s.text(Line("a", .bold) + Line("b")) == "\u{1B}[0;1ma\u{1B}[0mb"); #expect(s.text(Line("x", [.red, .italic])) == "\u{1B}[0;3;31mx\u{1B}[0m"); #expect(s.text(Line("x", .shade)) == "\u{1B}[0mx\u{1B}[0m"); var d = Screen(); d.dark = true; #expect(d.text(Line("x", .shade)).contains("48;5;237")) }
    /// Whatever is shown, and however the window changes, the terminal has all lines that were meant to stay, and below them the last lower end.
    @Test func anyChangeEndsUpRight() {
        var g = Dice(3)
        for _ in 0..<300 {
            var s = Screen(), glass = Glass(40, 30), stays: [String] = []; s.resize(40, 30)
            func line() -> Line { Line(String((0..<[0, 3, 10, 39, 40, 41, 50].randomElement(using: &g)!).map { _ in "abc def漢🎉-".randomElement(using: &g)! })).trimmingEnd() }
            for _ in 0..<20 {
                if Int.random(in: 0..<4, using: &g) == 0 { let w = [20, 25, 39, 40, 41, 60].randomElement(using: &g)!, h = Int.random(in: 26...40, using: &g); glass.resize(w, h); s.resize(w, h) }
                if Int.random(in: 0..<10, using: &g) == 0 { glass.feed(s.clear()); stays = [] }
                let said = (0..<[0, 0, 1, 3].randomElement(using: &g)!).map { _ in line() }, live = (0..<Int.random(in: 1...5, using: &g)).map { _ in line() }, k = Int.random(in: 0..<live.count, using: &g)
                glass.feed(s.show(said, live, cursor: (k, 0))); stays += said.map(\.string); var all = stays + live.map(\.string); while all.last == "" { all.removeLast() }
                #expect(glass.lines == all); #expect(glass.cursor.line == stays.count + k); if glass.lines != all { return }
            }
            glass.feed(s.show()); while stays.last == "" { stays.removeLast() }; #expect(glass.lines == stays)
        }
    }
    @Test func aTableThatFillsUp() {
        var r = Report(["Loops", "Prose", "Reading"], isLive: false); #expect(["1", "107", "1509", "2", "87", "1032"].map { r.added($0) }.joined() + r.ended() == "Loops   Prose   Reading\n    1     107      1509\n    2      87      1032\n")
        var live = Report(["Loops", "Prose"], isLive: true), g = Glass(80, 24); g.feed(live.added("1")); #expect(g.lines == ["  ┌───────┬───────┐", "  │ Loops │ Prose │", "  ├───────┼───────┤", "  │     1 │     … │", "  └───────┴───────┘"]); #expect(g.cursor == (4, 19) && !g.isCursorHidden)           // somebody could stop it at any time
        for x in ["107", "2", "87"] { g.feed(live.added(x)) }; g.feed(live.ended()); #expect(g.lines == ["  ┌───────┬───────┐", "  │ Loops │ Prose │", "  ├───────┼───────┤", "  │     1 │   107 │", "  │     2 │    87 │", "  └───────┴───────┘"]); #expect(!g.isCursorHidden)
    }
}
