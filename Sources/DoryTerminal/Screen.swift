// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// The lower end of a terminal, where things can still change. What is above it stays, and scrolls away as usual.
///
/// It only works out what to write, so that tests can look at it.
struct Screen {
    private(set) var width = 80, height = 24
    /// Whether the terminal is dark, if it has said so.
    var dark: Bool?
    private var lines: [Line] = [], at = (row: 0, column: 0)                            // what is there, and where the cursor is, counted from its first row
    private var cursor: (line: Int, column: Int)?, stale = false

    /// Terminals wrap lines that are too long for a new width once more, which moves the cursor to another row.
    mutating func resize(_ w: Int, _ h: Int) {
        let w = max(1, w), h = max(1, h); if w == width, h >= height { height = h; return }
        width = w; height = h; stale = true; let c = cursor ?? (max(0, lines.count - 1), 0); if c.line < lines.count { at = (lines[..<c.line].reduce(0) { $0 + $1.rows(w) } + c.column / w, c.column % w) }
    }
    /// Somebody else has written to the terminal: start again where the cursor is now.
    mutating func forget() { lines = []; at = (0, 0); cursor = nil; stale = false }
    /// Wipes the window, to start again at its top. What has scrolled out of it before stays where it is.
    mutating func clear() -> String { forget(); return "\u{1B}[2J\u{1B}[H" }

    /// Adds `said` to what stays, and puts `live` below it as the new lower end. Only what is different is written. Without a cursor, there is none to see.
    mutating func show(_ said: [Line] = [], _ live: [Line] = [], cursor to: (line: Int, column: Int)? = nil) -> String {
        func starts(_ l: [Line]) -> [Int] { var n = 0; return [0] + l.map { n += $0.rows(width); return n } }
        let new = said + live, was = starts(lines), now = starts(new); var out = "", row = at.row, last = max(at.row, was[lines.count] - 1)
        func go(_ r: Int) {
            if r < row { out += "\u{1B}[\(row - r)A" } else if min(r, last) > row { out += "\u{1B}[\(min(r, last) - row)B" }
            if r > last { out += String(repeating: "\n", count: r - last); last = r }; out += "\r"; row = r
        }
        if stale { go(0); out += "\u{1B}[J"; last = 0 }
        for (i, line) in new.enumerated() where stale || i >= lines.count || was[i] != now[i] || lines[i] != line {
            // Without an end of its own, a row would still count as the beginning of the next one. In a full row, that has to be said first: afterwards it would take the last character away.
            let isFull = line.end(width).column == width; if isFull { go(now[i + 1] - 1); out += "\u{1B}[K" }
            go(now[i]); out += text(line); row = now[i + 1] - 1; last = max(last, row); if !isFull { out += "\u{1B}[K" }
        }
        if !stale, was[lines.count] > now[new.count] { go(now[new.count]); out += "\u{1B}[J" }
        var end = (row: now[new.count] - (live.isEmpty ? 0 : 1), column: 0); if let to { end = (now[said.count + to.line] + to.column / width, to.column % width) }
        if !out.isEmpty || end != at { go(end.row); if end.column > 0 { out += "\u{1B}[\(end.column + 1)G" } }
        lines = live; at = (end.row - now[said.count], end.column); cursor = to; stale = false; if out.isEmpty { return "" }
        // all at once in terminals that can wait for the end, and without a cursor that jumps about in the others
        return "\u{1B}[?2026h\u{1B}[?25l" + out + (to != nil || live.isEmpty ? "\u{1B}[?25h" : "") + "\u{1B}[?2026l"
    }

    /// A line with its styles. Terminals disagree about how wide some emoji are, so after those the cursor is put where the next character belongs.
    func text(_ line: Line) -> String {
        var out = "", style: Style = [], n = 0
        for cell in line {
            if cell.style != style { out += cell.style.sequence(dark: dark); style = cell.style }
            let w = cell.columns; if n % width + w > width { out += "\u{1B}[K"; n += width - n % width }; out.append(cell.c == "\n" ? " " : cell.c); n += w           // no room for its second half
            if w == 2, cell.c.unicodeScalars.count > 1, n % width != 0 { out += "\u{1B}[\(n % width + 1)G" }
        }
        return style.isEmpty ? out : out + "\u{1B}[0m"
    }
}
