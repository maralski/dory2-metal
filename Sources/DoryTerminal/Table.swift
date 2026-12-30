// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A table with lines around its cells. A cell may have several lines.
struct Table {
    enum Side { case left, middle, right }
    var head: [Line], sides: [Side], rows: [[Line]] = []

    /// Columns that are too wide share what room there is; the narrow ones keep their width.
    func lines(_ width: Int) -> [Line] {
        let n = head.count, all = [head] + rows, room = width - 3 * n - 1
        func widest(_ k: Int, _ part: (Line) -> [Int]) -> Int { all.map { part($0[k]).max() ?? 0 }.max() ?? 0 }
        let full = (0..<n).map { max(1, widest($0) { $0.split { $0.c == "\n" }.map { Line($0).columns } }) }, words = (0..<n).map { min(24, widest($0) { $0.split { $0.c == "\n" || $0.isSpace }.map { Line($0).columns } }) }
        func shared(_ least: [Int]) -> [Int]? { for limit in stride(from: full.max() ?? 1, through: 1, by: -1) { let w = zip(full, least).map { min($0, max(limit, $1)) }; if w.reduce(0, +) <= room { return w } }; return nil }
        let widths = shared(words) ?? shared(Array(repeating: 1, count: n)) ?? Array(repeating: 1, count: n)                    // breaks words only if it has to
        let cells = all.map { row in (0..<n).map { k in row[k].split(omittingEmptySubsequences: false) { $0.c == "\n" }.flatMap { Line($0).wrapped(widths[k]) } } }, tall = cells.contains { $0.contains { $0.count > 1 } }
        func rule(_ a: String, _ b: String, _ c: String) -> Line { Line(a + widths.map { String(repeating: "─", count: $0 + 2) }.joined(separator: b) + c, .dim) }
        var out = [rule("┌", "┬", "┐")]
        for (r, row) in cells.enumerated() {
            if r == 1 || r > 1 && tall { out.append(rule("├", "┼", "┤")) }
            for i in 0..<(row.map(\.count).max() ?? 1) {
                var line: Line = []
                for k in 0..<n {
                    let x = i < row[k].count ? row[k][i] : [], gap = widths[k] - x.columns, before = [.left: 0, .middle: gap / 2, .right: gap][sides[k]]!
                    line += Line(k == 0 ? "│ " : " │ ", .dim) + Line.spaces(before) + x + Line.spaces(gap - before)
                }
                out.append(line + Line(" │", .dim))
            }
        }
        return out + [rule("└", "┴", "┘")]
    }
}

/// A table of numbers that fills up while they are being measured. In a file or a pipe it is plain text with a row at a time, so that other programs can read it.
public struct Report {
    private let head: [String], isLive: Bool; private var rows: [[String]] = [], screen = Screen()
    public init(_ head: [String]) { self.init(head, isLive: Terminal.isCapable) }
    init(_ head: [String], isLive: Bool) { self.head = head; self.isLive = isLive }
    /// The next number, or the first one of the next row.
    public mutating func add(_ s: String) { Terminal.write(added(s)) }
    /// There are no more.
    public mutating func end() { Terminal.write(ended()) }

    /// What to write for it
    mutating func added(_ s: String) -> String {
        if rows.isEmpty || rows.last!.count == head.count { rows.append([]) }; rows[rows.count - 1].append(s)
        // The cursor stays at the end, so that everything is in order if somebody stops the program.
        if isLive { let size = Terminal.size, l = lines(size.width); screen.resize(size.width, size.height); return screen.show([], l, cursor: (l.count - 1, min(l.last!.columns, size.width - 1))) }
        guard rows.last!.count == head.count else { return "" }; return (rows.count == 1 ? plain(head) : "") + plain(rows.last!)
    }
    mutating func ended() -> String { isLive ? screen.show(lines(screen.width)) : "" }
    private func lines(_ width: Int) -> [Line] {
        let full = rows.map { r in (0..<head.count).map { k in k < r.count ? Line(r[k], k == 0 ? .bold : []) : k == r.count ? Line("…", .dim) : [] } }
        return Table(head: head.map { Line($0, .bold) }, sides: head.map { _ in .right }, rows: full).lines(width - 2).map { Line.spaces(2) + $0 }
    }
    private func plain(_ r: [String]) -> String { zip(r, head).map { String(repeating: " ", count: max(0, $1.count - $0.count)) + $0 }.joined(separator: "   ") + "\n" }
}
