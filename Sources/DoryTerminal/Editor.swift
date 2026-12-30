// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// The text that somebody is typing, with the keys of readline, the ones that work in a shell.
struct Editor {
    private(set) var text: [Character] = [], at = 0
    /// Earlier questions, the last one at the end.
    var history: [String] = []
    private var place: Int?, draft: [Character] = []                                       // which of them is shown, and what was typed before
    private var killed: [Character] = [], undo: [(text: [Character], at: Int)] = [], goal: Int?
    private enum Last { case other, typed, killed }; private var last = Last.other
    /// What Control-R looks for, and the question where it was found.
    private(set) var search: (words: String, place: Int?)?; private var before: (text: [Character], at: Int) = ([], 0)

    enum Result: Equatable { case done, sent(String), unknown }
    var string: String { String(text) }
    var isEmpty: Bool { text.isEmpty }
    init(history: [String] = []) { self.history = history }

    /// `width` is the room for a row, as "up" and "down" go by rows.
    mutating func press(_ key: Key, width: Int) -> Result {
        if search != nil, let r = seek(key) { return r }
        let was = last; last = .other; let sameColumn = goal; goal = nil
        switch (key.kind, key.control, key.alt) {
        case (.text(let s), false, false): type(s, after: was)
        case (.pasted(let s), _, _): insert(s)
        case (.enter, false, false) where !key.shift:
            if at > 0, text[at - 1] == "\\" { change(at - 1..<at, to: ["\n"]) } else { return .sent(take()) }
        case (.enter, _, _), (.text("j"), true, _): insert("\n")
        // moving
        case (.left, false, false), (.text("b"), true, false): at = max(0, at - 1)
        case (.right, false, false), (.text("f"), true, false): at = min(text.count, at + 1)
        case (.left, _, _), (.text("b"), false, true): at = word(before: at)
        case (.right, _, _), (.text("f"), false, true): at = word(after: at)
        case (.home, _, _), (.text("a"), true, _): at = lineStart
        case (.end, _, _), (.text("e"), true, _): at = lineEnd
        case (.up, _, _), (.text("p"), true, _): goal = sameColumn; if !go(-1, width) { recall(-1) }
        case (.down, _, _), (.text("n"), true, _): goal = sameColumn; if !go(1, width) { recall(1) }
        // deleting
        case (.backspace, false, false): if at > 0 { change(at - 1..<at) }
        case (.delete, false, false), (.text("d"), true, false): if at < text.count { change(at..<at + 1) }
        case (.backspace, _, _): kill(word(before: at)..<at, was)
        case (.text("w"), true, _): var i = at; while i > 0, text[i - 1].isWhitespace { i -= 1 }; while i > 0, !text[i - 1].isWhitespace { i -= 1 }; kill(i..<at, was)
        case (.delete, _, _), (.text("d"), false, true): kill(at..<word(after: at), was)
        case (.text("u"), true, _): kill((lineStart == at ? max(0, at - 1) : lineStart)..<at, was)
        case (.text("k"), true, _): kill(at..<(lineEnd == at ? min(text.count, at + 1) : lineEnd), was)
        case (.text("y"), true, _): change(at..<at, to: killed)
        case (.text("t"), true, _): if at > 0, text.count > 1 { let i = min(at, text.count - 1); change(i - 1..<i + 1, to: [text[i], text[i - 1]]) }
        case (.text("_"), true, _), (.text("-"), true, _), (.text("z"), _, true): if let u = undo.popLast() { (text, at) = u; place = nil }
        case (.text("r"), true, _): search = ("", nil); before = (text, at)
        default: last = was; return .unknown
        }
        return .done
    }
    /// Another text instead, with the cursor at its end.
    mutating func set(_ s: String) { change(0..<text.count, to: Array(Editor.clean(s))) }
    /// Empties it, and returns what was in it.
    private mutating func take() -> String { let s = string; text = []; at = 0; undo = []; place = nil; draft = []; return s }

    // MARK: - changing

    private mutating func change(_ r: Range<Int>, to new: [Character] = [], as kind: Last = .other, new step: Bool = true) {
        if step { undo.append((text, at)); if undo.count > 200 { undo.removeFirst() } }; text.replaceSubrange(r, with: new); at = r.lowerBound + new.count; place = nil; last = kind
    }
    private mutating func insert(_ s: String, as kind: Last = .other, new step: Bool = true) {
        let head = Array(String(text[..<at]) + Editor.clean(s)); let end = at; change(0..<end, to: head, as: kind, new: step)                         // as a whole, since an accent joins the letter before it
    }
    /// Typed words are undone one by one, not by letters.
    private mutating func type(_ s: String, after was: Last) { insert(s, as: .typed, new: was != .typed || s == " " && at > 0 && text[at - 1] != " ") }
    /// Taken out for Control-Y. What is killed in one go stays together.
    private mutating func kill(_ r: Range<Int>, _ was: Last) {
        let cut = Array(text[r]); if was != .killed { killed = [] }; killed = r.upperBound == at && !cut.isEmpty ? cut + killed : killed + cut; if r.isEmpty { last = was } else { change(r, as: .killed) }
    }
    /// Without anything that the terminal could take for an order.
    static func clean(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").replacingOccurrences(of: "\t", with: "    ")
        return String(String.UnicodeScalarView(t.unicodeScalars.filter { $0 == "\n" || $0.properties.generalCategory != .control }))
    }

    // MARK: - moving

    private func isWord(_ i: Int) -> Bool { text[i].isLetter || text[i].isNumber || text[i] == "_" }
    private func word(before i: Int) -> Int { var i = i; while i > 0, !isWord(i - 1) { i -= 1 }; while i > 0, isWord(i - 1) { i -= 1 }; return i }
    private func word(after i: Int) -> Int { var i = i; while i < text.count, !isWord(i) { i += 1 }; while i < text.count, isWord(i) { i += 1 }; return i }
    private var lineStart: Int { (text[..<at].lastIndex(of: "\n") ?? -1) + 1 }
    private var lineEnd: Int { text[at...].firstIndex(of: "\n") ?? text.count }
    private func columns(_ r: Range<Int>) -> Int { text[r].reduce(0) { $0 + $1.columns } }
    /// The parts of the text that fill a row each.
    private func rows(_ width: Int) -> [Range<Int>] {
        var all: [Range<Int>] = [], start = 0
        while true {
            let end = text[start...].firstIndex(of: "\n") ?? text.count; all += text[start..<end].map { Cell($0) }.breaks(width).map { $0.lowerBound + start..<$0.upperBound + start }
            if end == text.count { return all }; start = end + 1
        }
    }
    /// One row up or down, in the same column if there is one. False if there is no such row.
    private mutating func go(_ step: Int, _ width: Int) -> Bool {
        let all = rows(width), r = all.lastIndex { $0.lowerBound <= at }!, column = goal ?? columns(all[r].lowerBound..<at); guard all.indices.contains(r + step) else { return false }
        let to = all[r + step]; var i = to.lowerBound, n = 0; while i < to.upperBound, n + text[i].columns <= column { n += text[i].columns; i += 1 }
        if i == to.upperBound, i > to.lowerBound, r + step + 1 < all.count, all[r + step + 1].lowerBound == i { i -= 1 }                                 // that would be the next row
        at = i; goal = column; return true
    }

    // MARK: - earlier questions

    private mutating func recall(_ step: Int) {
        let p = (place ?? history.count) + step; guard (0...history.count).contains(p) else { return }
        if place == nil { draft = text; undo.append((text, at)) }; place = p == history.count ? nil : p; text = place.map { Array(history[$0]) } ?? draft; at = text.count; goal = nil
    }
    /// The keys while Control-R looks for something. Nil: the search is over and the key means what it always does.
    private mutating func seek(_ key: Key) -> Result? {
        func find(_ words: String, before end: Int) -> Int? { words.isEmpty ? nil : history[..<max(0, min(end, history.count))].lastIndex { $0.range(of: words, options: .caseInsensitive) != nil } }
        guard let now = search else { return nil }; var words = now.words, hit: Int?
        switch (key.kind, key.control, key.alt) {
        case (.text(let s), false, false): words += s; hit = find(words, before: (now.place ?? history.count - 1) + 1)
        case (.pasted(let s), _, _): words += Editor.clean(s); hit = find(words, before: history.count)
        case (.backspace, false, false): words = String(words.dropLast()); hit = find(words, before: history.count)
        case (.text("r"), true, _): hit = find(words, before: now.place ?? history.count) ?? now.place
        case (.text("g"), true, _), (.text("c"), true, _): search = nil; (text, at) = before; return .done
        case (.escape, _, _), (.tab, _, _): search = nil; return .done
        default: search = nil; return nil
        }
        search = (words, hit); if let hit { text = Array(history[hit]); at = string.range(of: words, options: .caseInsensitive).map { string.distance(from: string.startIndex, to: $0.lowerBound) } ?? 0 }; return .done
    }

    // MARK: - how it looks

    /// At most `most` rows, the ones around the cursor, and where it is in them. The words that Control-R has found are underlined.
    func rows(_ width: Int, most: Int) -> (lines: [Line], cursor: (line: Int, column: Int), hidden: Int) {
        let all = rows(width), r = all.lastIndex { $0.lowerBound <= at }!, first = max(0, min(r - most / 2, all.count - most)), found = search.map { at..<min(text.count, at + ($0.place == nil ? 0 : $0.words.count)) }
        let lines = all[first..<min(all.count, first + most)].map { row in row.map { Cell(text[$0], found?.contains($0) == true ? [.underline, .cyan] : []) }.trimmingEnd() }
        return (lines, (r - first, min(width, columns(all[r].lowerBound..<at))), all.count - lines.count)
    }
}

/// The questions of earlier conversations, one per line as a JSON string.
struct History {
    let file: URL?; static let most = 1000
    /// Oldest first.
    func read() -> [String] {
        guard let file, let d = try? Data(contentsOf: file) else { return [] }
        let lines = d.split(separator: UInt8(ascii: "\n")), all = lines.suffix(History.most).compactMap { try? JSONDecoder().decode(String.self, from: $0) }
        if lines.count > 2 * History.most { try? all.compactMap(line).reduce(Data(), +).write(to: file, options: .atomic); chmod(file.path, 0o600) }; return all
    }
    func add(_ s: String) {
        guard let file, let line = line(s) else { return }; try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let f = open(file.path, O_WRONLY | O_CREAT | O_APPEND, 0o600); guard f >= 0 else { return }; line.withUnsafeBytes { _ = write(f, $0.baseAddress, $0.count) }; close(f)
    }
    private func line(_ s: String) -> Data? { let e = JSONEncoder(); e.outputFormatting = .withoutEscapingSlashes; return (try? e.encode(s)).map { $0 + [UInt8(ascii: "\n")] } }
}
