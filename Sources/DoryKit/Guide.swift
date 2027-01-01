// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// The form an answer must have.
public enum AnswerFormat: Sendable, Equatable {
    /// Any JSON object
    case json
    /// JSON that fits a JSON schema. Members come in the order of the schema. `pattern`, `format` and limits on lengths and numbers are not enforced. A schema that cannot be followed is an error, and so is one with more than
    /// 256 kinds of objects or lists for the same place. An `enum` can be as long as you like.
    case schema(JSON)
}

/// Follows JSON byte by byte and says what may come next. Where a schema leaves several possibilities open, all of them are followed at once.
struct JSONGuide {
    /// What a schema allows at one place. `literals`: one of these texts, in the order of their bytes and each only once; see `Builder.literals`.
    indirect enum Node: Equatable {
        case any, text, number(whole: Bool), literals([[UInt8]]), either([Node]), list(Node, ClosedRange<Int>), object([Member], others: Node?), named(String)
        /// The `id` is its place in the schema. Two members are the same if that is, whatever else they have in common.
        struct Member: Equatable { let id: Int, name: String, key: [UInt8], value: Node, needed: Bool; static func == (a: Member, b: Member) -> Bool { a.id == b.id } }
    }
    private enum Frame: Equatable {
        case value(Node)
        case literals([[UInt8]], Range<Int>, at: Int)                 // the range: those that still fit. Together they are one way to read the text, however many there are.
        case string(escape: Int)                                      // 0: none, 1: after \, 2 to 5: hex digits to come + 1
        case number(Digits, whole: Bool)
        case list(Node, ClosedRange<Int>, count: Int, open: Bool)     // `open`: a comma was read, so an item has to follow
        case object([Node.Member], others: Node?, next: Int, count: Int, open: Bool)
        case key([Int], at: Int, [Node.Member], others: Node?, count: Int)       // the members whose names still fit
        case anyKey(Node, escape: Int), colon(Node)
    }
    private enum Digits { case minus, zero, whole, dot, fraction, e, sign, exponent; var done: Bool { switch self { case .zero, .whole, .fraction, .exponent: true; default: false } } }
    /// What the parser has to put right in the value of a call, at a byte of it: the model often forgets the quote that ends a text, as in `{"say": "\"hi\"}, {"say": `. Sometimes the quote comes too late, after the
    /// bracket, or a comma comes before the end of a list or an object. `own`: here begins a text of the model's own where the schema lists values. It can be another spelling of one of them.
    private enum Repair { case quote, late, comma, own }
    /// One way to read the text. The last frame is the innermost. It `lacks` the last quote until the next member's name or the end has shown that the text was over. `lists`: the values that the schema lists in place of
    /// each of the model's own texts. They do not make two ways different.
    private struct State: Equatable { var stack: [Frame], space = 0, repairs: [(at: Int, what: Repair)] = [], lists: [[[UInt8]]] = [], lacks = false
        /// From the innermost frame on, because that is where they differ
        static func == (a: State, b: State) -> Bool { a.stack.count == b.stack.count && a.stack.indices.reversed().allSatisfy { a.stack[$0] == b.stack[$0] } && a.space == b.space && a.lacks == b.lacks && a.repairs.elementsEqual(b.repairs) { $0 == $1 } }
    }
    /// The last text in a call: which brackets are open in it, which ones at its end close nothing in it (the last two of `[1, 2]]}`), where it ends without the blanks there, and whether there is a quote before them.
    /// `white`: it begins or ends with white space there. `alone`: the last closing bracket came after such a place. `odd`: after the last `[` in it, there is a quote without its partner, as in `x["a`.
    /// `first`: after it, there is neither a quote nor a comma, as in `[^`.
    private struct LastText { var open: [UInt8] = [], extra: [UInt8] = [], end = 0, quoted = false, white = true, alone = false, odd = false, first = false }
    /// With so many states, it takes about as long as the model for a word.
    private static let mostSpace = 60, mostStates = 256
    static let lost = DoryError.text("the schema leaves more than \(mostStates) possibilities open at the same place, and no more can be followed")

    private let names: [String: Node], inCall: Bool; private var states: [State], text = LastText(), at = 0, comma = 0, gap: [UInt8]?, digit: Int?
    /// There were more ways to read the text than it follows, so it has lost some. What they allow would be refused from there on: an answer ends with the error `lost`, and in a call the guide gives up.
    private(set) var tooMany = false

    /// `ofTool`: the schema describes what a tool takes. Then a list can have fewer items than it asks for: the model has no more, and if more had to come, it would make them up. And it is no mistake if it is clear from
    /// the start that there can be too many ways to read a text. That shows on the way, in `tooMany`. `space`: whether white space can come before the JSON.
    init(_ f: AnswerFormat, ofTool: Bool = false, space: Bool = false) throws {
        switch f {
        case .json: self.init(.object([], others: .any), [:], space: space)
        case .schema(let s): var b = Builder(root: s, ofTool: ofTool); let n = try b.node(s); try b.checkCircles(); if !ofTool { try b.checkChoices() }; self.init(n, b.names, space: space)
        }
    }
    /// `end`: in a call, the text that has to follow the JSON. Without `space`, it begins as if there were as much white space already as there can be.
    private init(_ n: Node, _ names: [String: Node], then end: [UInt8] = [], space: Bool = true) { self.names = names; inCall = !end.isEmpty; states = [State(stack: (end.isEmpty ? [] : [.literals([end], 0..<1, at: 0)]) + [.value(n)], space: space ? 0 : JSONGuide.mostSpace)] }
    /// Whether the answer may end here
    var complete: Bool { states.contains { $0.stack.isEmpty || $0.stack.count == 1 && { if case .number(let d, _) = $0 { return d.done }; return false }($0.stack[0]) } }
    /// Whether these bytes fit the schema here
    func allows(_ bytes: [UInt8]) -> Bool {
        if escape == 0, bytes.allSatisfy({ $0 >= 32 && $0 != 34 && $0 != 92 }) { return true }        // most words inside a text
        var g = self; return bytes.allSatisfy { g.next($0, strictly: true) || g.tooMany }
    }
    mutating func add(_ bytes: [UInt8]) { for b in bytes { _ = next(b) } }
    /// Goes on by one byte. False if it cannot stand here. Unless it has to fit the schema `strictly`, a call can have a text of the model's own where the schema lists values; see `withOwnText`.
    mutating func next(_ b: UInt8, strictly: Bool = false) -> Bool {
        var out: [State] = [], last = 0
        for s in states {
            let n = out.count, depth = max(last, s.stack.count); last = s.stack.count
            JSONGuide.step(s, b, names, &out); if out.count == n, let s = nothing(s, before: b) { JSONGuide.step(s, b, names, &out) }
            if let s = ended(s, before: b) { JSONGuide.step(s, b, names, &out) }; if let s = late(s, b) { out.append(s) }; if let s = withoutComma(s, before: b) { JSONGuide.step(s, b, names, &out) }
            // Two ways to read a value, such as `integer` and `number`, are the same again after it. They stand next to each other. If both stayed, a list of such values would double them with every item. The word `1` of
            // an `enum` is over at its last digit, but the number `1` only at the comma after it. So it counts how deep either of them was.
            if n > 0, out.count > n, out[n].stack.count < depth, out[n] == out[n - 1] { let same = out.remove(at: n); out[n - 1].lists = zip(out[n - 1].lists, same.lists).map { $0 == $1 ? $0 : Array(Set($0 + $1)) } }
        }
        if out.isEmpty, !strictly, var g = withOwnText(before: b), g.next(b, strictly: true) { self = g; return true }
        if out.count > JSONGuide.mostStates { out.removeLast(out.count - JSONGuide.mostStates); tooMany = true }; if inCall { note(b) }; states = out; return !out.isEmpty
    }
    /// The same with a text of the model's own in place of the value that has begun or comes next here: the schema lists values, and the model wants none of them. A program can refuse that. If one of the list had to
    /// come, it would look right, such as Monday for Saturday. Nil if the schema lists nothing here, or if a value of the list only lacks its quote before this line break.
    func withOwnText(before b: UInt8) -> JSONGuide? {
        guard inCall, b != 10 || !allows([34]) else { return nil }; var g = self, read: [UInt8] = []
        g.states = states.compactMap { s in
            guard let top = s.stack.last else { return nil }; var x = s, list: [[UInt8]]?; x.stack.removeLast()
            switch top {
            case .literals(let all, let may, at: let n) where all[may.lowerBound][0] == 34: list = all; read = Array(all[may.lowerBound][..<n])
            case .value(let n): list = listed(n)
            case .list(let item, let r, count: let n, open: let open) where (open || n == 0) && n < r.upperBound: list = listed(item); x.stack.append(.list(item, r, count: n + 1, open: false))
            default: break
            }
            guard let list, x.stack.count > 1 else { return nil }; x.repairs.append((at - read.count, .own)); x.lists.append(list); x.stack.append(.value(.text)); return x
        }
        if g.states.isEmpty { return nil }; g.at -= read.count; for b in read { _ = g.next(b, strictly: true) }; return g
    }
    /// The values that a schema lists. `null` alone is no list: it only says that a value can be missing.
    private func listed(_ n: Node) -> [[UInt8]]? {
        switch n { case .literals(let all): n == Builder.null ? nil : all; case .either(let all): all.compactMap(listed).first; case .named(let r): names[r].flatMap(listed); default: nil }
    }
    /// The value of this list that is meant by a text, although it is spelled in another way: with other capitals, with other signs between the words as in `In progress` for `in_progress`, or in quotes as `"15"` for 15. Nil if
    /// there is none or more than one. In a word of up to three letters, capitals can make the difference, as in `mW` and `MW` or `M` and `m`.
    private static func meant(by text: [UInt8], in all: [[UInt8]]) -> [UInt8]? {
        func plain(_ json: [UInt8]) -> String {
            let s = String(decoding: json, as: UTF8.self), c = Array(((try? JSON(parsing: s))?.string ?? s).trimmingCharacters(in: CharacterSet(charactersIn: " '")))
            let word = String(c.indices.flatMap { i -> [Character] in
                guard " -_".contains(c[i]), i > 0, i < c.count - 1 else { return [c[i]] }; return c[i - 1].isLetter && c[i + 1].isLetter ? [] : [" "]
            })
            let letters = word.filter(\.isLetter), usual = letters.count > 1 && [letters.lowercased(), letters.uppercased(), letters.capitalized].contains(letters); return usual || letters.count > 3 ? word.lowercased() : word
        }
        let word = plain(text), same = all.filter { plain($0) == word }; return same.count == 1 ? same[0] : nil
    }
    /// The reading in which `null` comes although the schema does not allow it there: the model has no value for this place. A program can refuse that, or ask for the value. If the model had to write something that
    /// fits, it would make up a number or a word, and nobody could see that.
    private func nothing(_ s: State, before b: UInt8) -> State? {
        guard inCall, b == 110, let top = s.stack.last else { return nil }; var x = s; x.stack.removeLast()
        switch top {
        case .value where x.stack.count > 1: break
        case .list(let item, let r, count: let n, open: let open) where (open || n == 0) && n < r.upperBound: x.stack.append(.list(item, r, count: n + 1, open: false))
        default: return nil
        }
        x.stack.append(.value(Builder.null)); return x
    }
    /// The reading in which the open text was over before this comma or bracket and only lacks its quote. A bracket that closes one in the text belongs to the text. Where an object can have any names, `, "a": ` can
    /// also be a part of the text without its backslashes, so there has to be a quote before the comma.
    private func ended(_ s: State, before b: UInt8) -> State? {
        guard inCall, b == 44 || (b == 93 || b == 125) && text.open.last != b - 2, case .string(escape: 0)? = s.stack.last else { return nil }
        var x = s; x.stack.removeLast(); x.repairs.append((text.end, .quote)); x.lacks = true
        if b == 44, !text.quoted, case .object(_, others: .some, next: _, count: _, open: _)? = x.stack.last { return nil }; return x
    }
    /// The reading in which this quote was meant for the place before the last bracket: `b}"` instead of `b"}`. A bracket that stands alone is one of the text.
    private func late(_ s: State, _ b: UInt8) -> State? {
        guard b == 34, s.lacks, s.repairs.last?.at == at - 1, !text.extra.isEmpty, !text.alone else { return nil }; var x = s; x.repairs[x.repairs.count - 1].what = .late; x.lacks = false; return x
    }
    /// The reading in which the comma before this bracket is one too many
    private func withoutComma(_ s: State, before b: UInt8) -> State? {
        guard inCall, b == 93 || b == 125, !s.lacks, let top = s.stack.last else { return nil }; var x = s; x.repairs.append((comma, .comma))
        switch top {
        case .list(let item, let r, count: let n, open: true): x.stack[x.stack.count - 1] = .list(item, r, count: n, open: false)
        case .object(let m, others: let o, next: let i, count: let n, open: true): x.stack[x.stack.count - 1] = .object(m, others: o, next: i, count: n, open: false)
        default: return nil
        }
        return x
    }
    private mutating func note(_ b: UInt8) {
        let e = escape; if b == 44 { comma = at }; at += 1
        if (48...57).contains(b) { digit = at } else if b > 32, ![44, 93, 125].contains(b) { digit = nil }              // the last digit, as long as only white space, commas and closing brackets come after it
        switch (e, b) {
        case (nil, 34): text = LastText(end: at); return                                            // a text begins
        case (nil, _): gap = b == 58 ? [] : b > 32 ? nil : gap.map { $0 + [b] }; return             // outside of a text: the white space after a colon
        case (0, 34), (0, 0...32): return                                                           // its end, or white space that can come after it
        case (0, 91), (0, 123): text.open.append(b); text.extra = []; if b == 91 { text.odd = false; text.first = true }
        case (0, 93), (0, 125): text.alone = text.white; if text.open.last == b - 2 { text.open.removeLast() } else { text.extra.append(b) }        // in ASCII, `]` is two after `[`, and `}` two after `{`
        case (0, 92), (1, 110), (1, 114), (1, 116): break                                           // other white space
        default: text.extra = []; if b == 44 { text.first = false }
        }
        text.end = at; text.quoted = e == 1 && b == 34; if text.quoted { text.odd.toggle(); text.first = false }; text.white = e == 1 && (b == 110 || b == 114 || b == 116)
    }
    /// A value of a call that it has followed to its end, as JSON. In JSON that is right already, only the spelling of listed values can change. Nil if the last text lacks its quote and the brackets of the end are there
    /// twice, as in `b}]}]`: then nobody can tell where it ends.
    func repaired(_ s: [UInt8]) -> String? {
        guard var x = states.first(where: \.stack.isEmpty) else { return nil }; var out = s
        if let i = x.repairs.last?.at, case let end = s[i...].filter({ $0 > 32 }), text.extra.suffix(2 * end.count) == (end + end)[...] { return nil }
        for (i, what) in x.repairs.reversed() {
            switch what {
            case .quote: out.insert(34, at: i)
            case .late: out.swapAt(i, i + 1)
            case .comma: out.remove(at: i)
            case .own:
                var end = i + 1; while end < out.count, out[end] != 34 { end += out[end] == 92 ? 2 : 1 }; let list = x.lists.removeLast()
                if end < out.count, let word = JSONGuide.meant(by: Array(out[i...end]), in: list) { out.replaceSubrange(i...end, with: word) }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
    /// Whether the reading in which the open text was over before goes on with these bytes. Nil if there is none.
    func isOver(_ bytes: [UInt8]) -> Bool? { guard let i = states.first(where: \.lacks)?.repairs.last?.at else { return nil }; var g = self; return bytes.allSatisfy { g.next($0) } && g.states.contains { $0.repairs.contains { $0.at == i } } }
    /// In a call: whether a number was written last. It can go on or be over, as 1 is if the schema lists 1 and 15.
    var inNumber: Bool {
        states.contains { s in
            switch s.stack.last {
            case .number?: true
            case .literals(let all, let may, at: let at)?: at > 0 && (45...57).contains(all[may.lowerBound][0])            // a minus sign or a digit
            case .list?, .object?: digit == at
            default: false
            }
        }
    }
    /// Whether nothing can stand in for a word that cannot stand here, because nobody could see that the value is another one.
    ///
    /// So it is if the word breaks a number: one has to begin or go on here, and the word is not only what comes after it, as with the `*` of `3 * 24`, the first `(` of `(3 + 4) * 2`, the point of `2.5` where the schema asks
    /// for a whole number, and the 5 of 35 where it lists 15, 30 and 60. After a finished number, a quote, a comma or a bracket does not break it. Another digit does, also after white space or a comma, as in `3 000` and
    /// `3,000`, and after the bracket that `closing` puts in before such a comma.
    ///
    /// It is the same with a number, a bracket or a comma where the schema lists other values: the model wants a list of two days where there can be only one, or it has no value.
    func mustStay(_ word: [UInt8]) -> Bool {
        guard let first = word.first(where: { $0 > 32 }) else { return false }; let digits = UInt8(48)...57
        if inNumber { return !Array("\",[]{}".utf8).contains(first) || ![44, 93, 125].contains { allows([$0]) } }
        func breaks(_ n: Node) -> Bool { digits.contains { allows([$0]) } || listed(n) != nil && (digits.contains(first) || Array("-,[]{}".utf8).contains(first)) }
        return states.contains { s in
            switch s.stack.last {
            case .value(let n)?: breaks(n)
            case .list(let item, _, count: let n, open: let open)?: (open || n == 0) && breaks(item) || digit != nil && digits.contains(first)
            case .object?: digit != nil && digits.contains(first)
            default: false
            }
        }
    }
    /// Whether a text that the schema lists has begun
    var inListedText: Bool { states.contains { if case .literals(let all, let may, at: let n)? = $0.stack.last { n > 0 && all[may.lowerBound][0] == 34 } else { false } } }
    /// Whether white space was written last, outside of texts, names and constants
    var inSpace: Bool { states.allSatisfy { $0.space > 0 } }
    /// If the value of a member begins on a line of its own here: the blanks before it on this line
    var indent: [UInt8]? { gap.flatMap { g in g.lastIndex(of: 10).map { Array(g[($0 + 1)...]) } } }
    /// If a text is open, or a name that can be any, how far an escape in it has come; 0 where a quote would end it
    var escape: Int? { for s in states { switch s.stack.last { case .string(let e)?, .anyKey(_, let e)?: return e; default: break } }; return nil }
    /// The brackets that would complete it from here
    var missing: [UInt8] {
        var g = self, all: [UInt8] = []; let most = states.map(\.stack.count).max() ?? 0
        while all.count < most, let b = [93, 125].first(where: { g.allows([$0]) }) { g.add([b]); all.append(b) }; return all
    }
    /// Whether one of these brackets is at the end of the last text, which can still be open
    var hasBracketInText: Bool { var g = self; if escape == 0 { g.text.extra = []; g.add([34]) }; return g.missing.contains { text.extra.contains($0) } }
    /// Whether these bytes look like what comes after the last text, even if they are wrong there: a comma or a bracket. A backslash can only be in a text. In a list in the text, a quote before a comma or `]` belongs
    /// to the text if it has a partner there, as in `x["a`, and one before `]` also if it is in the first item, as in `[^"]`.
    func seemsToEnd(before b: some Collection<UInt8>) -> Bool {
        guard !b.contains(92), let c = b.first(where: { ![9, 10, 13, 32].contains($0) }) else { return false }
        return c == 125 || (c == 44 || c == 93) && !(text.open.last == 91 && (text.odd || text.first && c == 93))
    }
    /// In a call: whether the value has begun and is not complete, at least in one reading
    var isOpen: Bool { states.contains { s in if s.stack.count == 2, case .value = s.stack[1] { false } else { s.stack.count > 1 } } }

    /// For the schema of a tool, before anything was read: its parameters, or nil if it allows others as well. A value that can only be a list or an object, or null where that is allowed, comes
    /// with a guide that ends with the text `end`.
    func parameters(then end: [UInt8]) -> [(name: String, needed: Bool, value: JSONGuide?)]? {
        func kinds(_ n: Node) -> [Node] { switch n { case .either(let all): all.flatMap(kinds); case .named(let r): names[r].map(kinds) ?? []; default: [n] } }
        guard case .value(let n)? = states.first?.stack.last, case let all = kinds(n), all.count == 1, case .object(let members, others: nil) = all[0] else { return nil }
        return members.map { m in
            let all = kinds(m.value), lists = all.filter { switch $0 { case .list, .object: true; default: false } }, null = all.filter { $0 == Builder.null }
            let none = null.isEmpty ? [] : [Node.literals([Array("None".utf8)])]                   // the template writes it as Python does
            return (m.name, m.needed, !lists.isEmpty && all.count == lists.count + null.count ? JSONGuide(Builder.either(all + none), names, then: end) : nil)
        }
    }

    private static func step(_ s: State, _ b: UInt8, _ names: [String: Node], _ out: inout [State]) {
        guard let top = s.stack.last else { return }                  // nothing may follow the end
        var x = s; x.space = 0
        func become(_ f: Frame) { x.stack[x.stack.count - 1] = f; out.append(x) }
        func pop() { x.stack.removeLast(); out.append(x) }
        func into(_ then: Frame, _ f: Frame, now: Bool = false) { x.stack[x.stack.count - 1] = then; x.stack.append(f); if now { step(x, b, names, &out) } else { out.append(x) } }
        func space() -> Bool { guard b == 32 || b == 10 || b == 13 || b == 9 else { return false }; if s.space < mostSpace, b == 32 || !s.lacks { x.space = s.space + 1; out.append(x) }; return true }
        /// Those of the texts that go on with `b` stand together. The first of them can end here: `1` stands before `12`.
        func word(_ all: [[UInt8]], _ may: Range<Int>, at: Int) {
            let from = may.start { all[$0][at] >= b }; guard from < may.upperBound, all[from][at] == b else { return }
            let ends = all[from].count == at + 1, left = (ends ? from + 1 : from)..<(from..<may.upperBound).start { all[$0][at] > b }; if !left.isEmpty { become(.literals(all, left, at: at + 1)) }; if ends { pop() }
        }
        /// Inside a string: the new state of the escape, -1 at the closing quote, nil if `b` cannot stand here
        func inside(_ e: Int) -> Int? {
            switch e {
            case 0: return b == 34 ? -1 : b == 92 ? 1 : b >= 32 ? 0 : nil
            case 1: return b == UInt8(ascii: "u") ? 5 : Array("\"\\/bfnrt".utf8).contains(b) ? 0 : nil
            default: let hex = (48...57).contains(b) || (65...70).contains(b) || (97...102).contains(b); return hex ? (e == 2 ? 0 : e - 1) : nil
            }
        }
        switch top {
        case .value(let n):
            if space() { return }; if s.lacks, b != UInt8(ascii: "{"), b != UInt8(ascii: "[") { return }
            switch n {
            case .named(let name): if let m = names[name] { x.stack[x.stack.count - 1] = .value(m); step(x, b, names, &out) }
            case .either(let all): for m in all { var y = x; y.stack[y.stack.count - 1] = .value(m); step(y, b, names, &out) }
            case .any:
                let m: Node = switch b { case UInt8(ascii: "{"): .object([], others: .any); case UInt8(ascii: "["): .list(.any, 0...Int.max); case 34: .text; case UInt8(ascii: "t"): Builder.yes; case UInt8(ascii: "f"): Builder.no; case UInt8(ascii: "n"): Builder.null; default: .number(whole: false) }
                x.stack[x.stack.count - 1] = .value(m); step(x, b, names, &out)
            case .text: if b == 34 { become(.string(escape: 0)) }
            case .literals(let all): word(all, all.indices, at: 0)
            case .number(let whole): if b == UInt8(ascii: "-") { become(.number(.minus, whole: whole)) } else if b == 48 { become(.number(.zero, whole: whole)) } else if (49...57).contains(b) { become(.number(.whole, whole: whole)) }
            case .list(let item, let r): if b == UInt8(ascii: "[") { become(.list(item, r, count: 0, open: false)) }
            case .object(let m, let others): if b == UInt8(ascii: "{") { become(.object(m, others: others, next: 0, count: 0, open: false)) }
            }
        case .literals(let all, let may, let at): word(all, may, at: at)
        case .string(let e): if let n = inside(e) { if n < 0 { pop() } else { become(.string(escape: n)) } }
        case .anyKey(let n, let e): if let m = inside(e) { become(m < 0 ? .colon(n) : .anyKey(n, escape: m)) }
        case .colon(let n): if space() { return }; if b == UInt8(ascii: ":") { become(.value(n)) }
        case .number(let d, let whole):
            let digit = (48...57).contains(b), to: Digits?
            switch d {
            case .minus: to = b == 48 ? .zero : digit ? .whole : nil
            case .zero, .whole: to = d == .whole && digit ? .whole : !whole && b == UInt8(ascii: ".") ? .dot : !whole && (b | 32) == UInt8(ascii: "e") ? .e : nil
            case .dot, .fraction: to = digit ? .fraction : d == .fraction && (b | 32) == UInt8(ascii: "e") ? .e : nil
            case .e: to = digit ? .exponent : b == UInt8(ascii: "+") || b == UInt8(ascii: "-") ? .sign : nil
            case .sign, .exponent: to = digit ? .exponent : nil
            }
            if let to { become(.number(to, whole: whole)) } else if d.done { x.stack.removeLast(); step(x, b, names, &out) }        // the number ended before this byte
        case .list(let item, let r, let count, let open):
            if space() { return }
            if b == UInt8(ascii: "]") { if !open, count >= r.lowerBound { pop() } }
            else if b == UInt8(ascii: ","), !open { if count > 0, count < r.upperBound { become(.list(item, r, count: count, open: true)) } }
            else if open || count == 0, count < r.upperBound { into(.list(item, r, count: count + 1, open: false), .value(item), now: true) }
        case .object(let m, let others, let next, let count, let open):
            if space() { return }
            let must = (next..<m.count).first { m[$0].needed }
            if b == UInt8(ascii: "}") { if !open, must == nil { pop() } }
            else if b == UInt8(ascii: ",") { if !open, count > 0, next < m.count || others != nil { become(.object(m, others: others, next: next, count: count, open: true)) } }
            else if b == 34, open || count == 0 {                     // the members up to the next one that is needed
                x.lacks = false; let may = Array(next..<(must.map { $0 + 1 } ?? m.count))
                if !may.isEmpty { var y = x; y.stack[y.stack.count - 1] = .key(may, at: 1, m, others: others, count: count); out.append(y) }
                if must == nil, let others { into(.object(m, others: others, next: m.count, count: count + 1, open: false), .anyKey(others, escape: 0)) }
            }
        case .key(let may, let at, let m, let others, let count):
            let left = may.filter { m[$0].key[at] == b }; guard !left.isEmpty else { return }
            if let i = left.first(where: { m[$0].key.count == at + 1 }) { into(.object(m, others: others, next: i + 1, count: count + 1, open: false), .colon(m[i].value)) } else { become(.key(left, at: at + 1, m, others: others, count: count)) }
        }
    }

    private struct Builder {
        let root: JSON, ofTool: Bool; var names: [String: Node] = [:], choices: [Node] = [], places = 0
        static let yes = literals([true]), no = literals([false]), null = literals([nil])
        static func literals(_ all: [JSON]) -> Node { literals(all.map { Array($0.compact.utf8) }) }
        private static func literals(_ all: [[UInt8]]) -> Node { .literals(Set(all).sorted { $0.lexicographicallyPrecedes($1) }) }
        /// One of several. All that are literals are followed as one.
        static func either(_ all: [Node]) -> Node {
            var words: [[UInt8]] = [], others: [Node] = []; for n in all { if case .literals(let w) = n { words += w } else { others.append(n) } }
            if !words.isEmpty { others.append(literals(words)) }; return others.count == 1 ? others[0] : .either(others)
        }
        /// Whether all members of an `anyOf` can be followed. If they begin with different signs, only those with the same one count.
        func checkChoices() throws { for n in choices { for b in "{[\"".utf8 { var g = JSONGuide(n, names); _ = g.next(b); if g.tooMany { throw JSONGuide.lost } } } }
        /// A definition that leads back to itself without a list or an object in between could never be fulfilled.
        func checkCircles() throws {
            func visit(_ n: Node, _ path: Set<String>) throws {
                switch n {
                case .named(let r): guard !path.contains(r) else { throw DoryError.text("\(r) refers to itself") }; if let m = names[r] { try visit(m, path.union([r])) }
                case .either(let all): for m in all { try visit(m, path) }
                default: break
                }
            }
            for r in names.keys { try visit(.named(r), []) }
        }
        mutating func node(_ s: JSON) throws -> Node {
            if case .bool(let b) = s { guard b else { throw DoryError.text("the schema allows nothing in one place") }; return .any }
            guard let members = s.object else { throw DoryError.text("a JSON schema must be an object") }
            if members.isEmpty { return .any }
            if let r = s["$ref"]?.string {
                guard r.hasPrefix("#") else { throw DoryError.text("the schema refers to \(r), outside itself") }
                if names[r] == nil {
                    var at = root; for part in r.dropFirst().split(separator: "/") { guard let n = at[part.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")] else { throw DoryError.text("the schema has no \(r)") }; at = n }
                    names[r] = .any; if at["$ref"]?.string == r { throw DoryError.text("\(r) refers to itself") }; names[r] = try node(at)
                }
                return .named(r)
            }
            if let c = s["const"] { return Builder.literals([c]) }
            if let e = s["enum"]?.array { guard !e.isEmpty else { throw DoryError.text("an empty enum in the schema") }; return Builder.literals(e) }
            for k in ["anyOf", "oneOf"] { if let a = s[k]?.array { guard !a.isEmpty else { throw DoryError.text("an empty \(k) in the schema") }; let n = Builder.either(try a.map { try node($0) }); choices.append(n); return n } }
            if let a = s["allOf"]?.array { guard a.count == 1 else { throw DoryError.text("allOf with several schemas is not supported") }; return try node(a[0]) }
            if let kinds = s["type"]?.array { return Builder.either(try kinds.map { k in try node(.object(members.map { $0.key == "type" ? .init("type", k) : $0 })) }) }
            switch s["type"]?.string ?? (s["properties"] != nil ? "object" : s["items"] != nil ? "array" : "any") {
            case "string": return .text
            case "number": return .number(whole: false)
            case "integer": return .number(whole: true)
            case "boolean": return Builder.literals([true, false])
            case "null": return Builder.null
            case "array": let low = ofTool ? 0 : max(0, s["minItems"]?.int ?? 0); return .list(try s["items"].map { try node($0) } ?? .any, low...max(low, s["maxItems"]?.int ?? .max))
            case "object":
                let needed = Set((s["required"]?.array ?? []).compactMap(\.string)), m = try (s["properties"]?.object ?? []).map { places += 1; return Node.Member(id: places, name: $0.key, key: Array(JSON.string($0.key).compact.utf8), value: try node($0.value), needed: needed.contains($0.key)) }
                let more = s["additionalProperties"]; return .object(m, others: try more == .bool(false) ? nil : more?.object != nil ? node(more!) : m.isEmpty || more == .bool(true) ? .any : nil)
            case "any": return .any
            case let t: throw DoryError.text("the schema has the unknown type '\(t)'")
            }
        }
    }
}

private extension Range<Int> {
    /// Where something begins to be true that stays true from there on: the end if it never is
    func start(where isTrue: (Int) -> Bool) -> Int { var a = lowerBound, b = upperBound; while a < b { let m = (a + b) / 2; if isTrue(m) { b = m } else { a = m + 1 } }; return a }
}

/// Follows a function call byte by byte, in the form that the model learned:
///
///     <function=NAME>
///     <parameter=KEY>
///     VALUE
///     </parameter>
///     </function>
///
/// Only the tools of the request can be called, and only with parameters that they have: each once, and all that are required. A value that has to be a list or an object is JSON that fits its
/// schema, except that `null` can come for every value in it, and a text of the model's own where the schema lists values, and that lists can be too short. It can only break if the model ends it
/// too early or writes something else where a number has to come; see `Guide.endsEarly` and `Guide.meaning`. Other values are plain text and stay free. So does the rest of a call if the tool takes
/// other parameters, too, or if its schema cannot be followed.
struct CallGuide {
    private typealias Parameter = (name: String, needed: Bool, value: JSONGuide?)
    private enum Next { case tool(Tool), value(Int), end }
    /// `text`: the end of a plain text that could belong to a tag
    private enum Place { case tags([(text: [UInt8], then: Next)], at: Int), json(JSONGuide), text([UInt8]), end, free }
    private static let own = Array("<parameter".utf8), close = Array("\n</parameter>\n".utf8)
    private var place: Place, left: [Parameter] = []

    init(_ tools: [Tool]) { place = .tags(tools.map { (Array("\n<function=\($0.name)>\n".utf8), .tool($0)) }, at: 0) }

    /// Whether the call may end here
    var complete: Bool { switch place { case .end, .free: true; case .text: !left.contains { $0.needed }; case .tags, .json: false } }
    var isFree: Bool { if case .free = place { true } else { false } }
    var isText: Bool { if case .text = place { true } else { false } }
    func allows(_ bytes: [UInt8]) -> Bool {
        switch place {
        case .free: return true
        case .text(let end) where end.isEmpty && !bytes.contains { $0 == 10 || $0 == 60 }: return true
        case .json(let g) where g.allows(bytes): return true
        default: var c = self; return bytes.allSatisfy { c.next($0, strictly: true) }
        }
    }
    /// Whether it can go on with these bytes, maybe with a text of the model's own where the schema lists values
    func follows(_ bytes: [UInt8]) -> Bool { var c = self; return bytes.allSatisfy { c.next($0) } }
    /// Whether a text in JSON is open
    var inText: Bool { if case .json(let g) = place { g.escape != nil } else { false } }
    /// Whether a list or an object has begun and is not complete
    var isOpen: Bool { if case .json(let g) = place { g.isOpen } else { false } }
    var inNumber: Bool { if case .json(let g) = place { g.inNumber } else { false } }
    var inListedText: Bool { if case .json(let g) = place { g.inListedText } else { false } }
    func mustStay(_ word: [UInt8]) -> Bool { if case .json(let g) = place { g.mustStay(word) } else { false } }
    var indent: [UInt8]? { if case .json(let g) = place { g.indent } else { nil } }
    /// Whether a text in JSON ends with `\u` after these bytes
    func needsDigits(after b: [UInt8]) -> Bool { if case .json(var g) = place { g.add(b); return g.escape == 5 }; return false }
    /// The first of these bytes that ends a text in JSON or cannot stand in one, and whether it comes after a backslash. A value that the schema lists is no text here, unless the model makes one of its own of it.
    func endOfText(_ bytes: [UInt8]) -> (at: Int, escaped: Bool)? {
        guard case .json(var g) = place else { return nil }
        for (i, b) in bytes.enumerated() {
            let e = g.escape ?? (g.allows([b]) ? nil : g.withOwnText(before: b)?.escape); if e == 0, b == 34 || b == 10 { return (i, false) }; if !g.next(b) { return e == 0 || e == 1 ? (i, e == 1) : nil }
        }
        return nil
    }
    /// After something that does not fit, the rest of the call is free. Either the model did not write it, or it ended a value too early or broke a number; see `Guide.endsEarly` and `Guide.meaning`.
    mutating func add(_ bytes: [UInt8]) { for b in bytes where !next(b) { place = .free } }
    /// These bytes up to the first comma or bracket that does not fit, with the brackets that are missing before it: `},` for the comma after the last member of an object. Nil if brackets do not help.
    func closing(before b: some Collection<UInt8>) -> [UInt8]? {
        guard case .json(var g) = place else { return nil }; var out: [UInt8] = []
        for c in b { if g.allows([c]) { g.add([c]); out.append(c); continue }; let all = g.missing; return [44, 93, 125].contains(c) ? all.indices.map { all[...$0] + [c] }.first { g.allows($0) }.map { out + $0 } : nil }; return nil
    }
    /// The bracket that comes next if a value needs nothing but brackets. Nil if one of them is in its last text.
    var bracket: UInt8? { if case .json(let g) = place, g.escape == nil, !g.hasBracketInText { g.missing.first } else { nil } }
    var hasBracketInText: Bool { if case .json(let g) = place { g.hasBracketInText } else { false } }
    func seemsToEnd(before b: some Collection<UInt8>) -> Bool { if case .json(let g) = place { g.seemsToEnd(before: b) } else { true } }
    func isOver(_ bytes: [UInt8]) -> Bool? { if case .json(let g) = place { g.isOver(bytes) } else { nil } }
    /// A value in JSON as the guide has read it: with the quotes that the model forgot, without a comma too many, and with listed values as they are listed. Nil if the guide does not know this tool's schema or would not
    /// have let the value pass.
    static func repaired(_ value: String, of key: String, in tool: Tool?) -> String? {
        guard let tool, var g = parameters(of: tool)?.first(where: { $0.name == key })?.value else { return nil }; let b = Array(value.utf8); return (b + close).allSatisfy { g.next($0) } ? g.repaired(b) : nil
    }
    /// Nil if the tool is left alone
    private static func parameters(of t: Tool) -> [Parameter]? { guard let s = t.parameters, !saysMore(s) else { return nil }; return (try? JSONGuide(.schema(s), ofTool: true))?.parameters(then: close) }

    private mutating func next(_ b: UInt8, strictly: Bool = false) -> Bool {
        switch place {
        case .tags(let all, let at):
            let may = all.filter { $0.text[at] == b }; if may.isEmpty { return false }
            guard let tag = may.first(where: { $0.text.count == at + 1 }) else { place = .tags(may, at: at + 1); return true }
            switch tag.then {
            case .tool(let t): if let all = CallGuide.parameters(of: t) { left = all; place = tags } else { place = .free }
            case .value(let i): place = left.remove(at: i).value.map { .json($0) } ?? .text([10])
            case .end: place = .end
            }
        case .json(var g): guard g.next(b, strictly: strictly) else { return false }; place = g.complete ? tags : g.tooMany ? .free : .json(g)
        case .text(var end):
            if end == CallGuide.close, b == 60 { place = tags; return next(b) }                    // a line `</parameter>` and then `<`: that was the value
            end.append(b); while !CallGuide.own.starts(with: end), !CallGuide.close.starts(with: end) { end.removeFirst() }
            place = end == CallGuide.own ? .free : .text(end)                                      // a text with such elements of its own: nobody can tell where it ends
        case .end: return false
        case .free: break
        }
        return true
    }
    /// Whether a schema allows something that `JSONGuide` would forbid, because it does not look at these words or only at one of two
    private static func saysMore(_ s: JSON) -> Bool {
        s["patternProperties"] != nil || s["prefixItems"] != nil && s["items"] != nil || s["properties"] != nil && ["anyOf", "oneOf", "allOf", "$ref"].contains { s[$0] != nil } || (s.object ?? []).contains { saysMore($0.value) } || (s.array ?? []).contains(where: saysMore)
    }
    /// What can follow the name of the function or a value
    private var tags: Place { .tags(left.indices.map { (Array("<parameter=\(left[$0].name)>\n".utf8), .value($0)) } + (left.contains { $0.needed } ? [] : [(Array("</function>\n".utf8), .end)]), at: 0) }
}

/// Keeps what the model writes to the form that was asked for: the answer to its format, and function calls to what the tools take. Reasoning stays free, and so does an answer without a format.
struct Guide {
    private enum Place { case before, inside, free }
    private var place: Place, json: JSONGuide?, call: CallGuide?, started = false; private let tokenizer: Tokenizer, tools: [Tool]

    /// Nil if there is nothing to keep to. The model can call a function instead of answering, or has to if `must` says so.
    init?(_ f: AnswerFormat?, _ t: Tokenizer, thinking: Bool, tools: [Tool], call must: Prompt.Call = .free) throws {
        json = try f.map { try JSONGuide($0, space: !tools.isEmpty) }; tokenizer = t; self.tools = tools; place = json == nil || must != .free ? .free : thinking ? .before : .inside; if json == nil, tools.isEmpty { return nil }
        if must != .free { call = CallGuide(tools); call!.add(Array("\n\(must.start)".utf8)) }
    }
    var active: Bool { call.map { !$0.isFree } ?? (place == .inside) }
    /// Whether it can no longer say what the schema allows. The answer must not go on then: it would look right without being so.
    var isLost: Bool { json?.tooMany ?? false }
    /// Whether a text in the JSON of a call is open. Almost any word can go on with it, so a word that does not fit must not simply give way to the next best one: that would put something into the text
    /// that the model did not mean. After the last member of an object, it often wants `",` instead of `"}` and is almost certain of it. The next best word is a bracket inside the text.
    var inText: Bool { call?.inText ?? false }
    /// Whether white space can come here only if the model wants it, and not in place of a word that does not fit. In the JSON of an answer that is so right after other white space, because more of it would only put it off;
    /// see `Instead`. The first blank may stand in, or numbers go wrong: if the model wants a text after `"born":`, the next best word is ` -`, since no digit comes with a blank before it. Before the JSON has begun, the
    /// same goes for the mark of a call. The model writes a line break before a call, so if it does not want one of the two, it wants to answer.
    var spaceMustBeMeant: Bool { call == nil && place == .inside && (!started || json!.inSpace) }
    /// Whether a list or an object of a call is open. Then what the model wants counts, even if it does not fit; see `endsEarly`.
    var isOpen: Bool { call?.isOpen ?? false }
    /// What comes instead of a word that does not fit: one of these, and as a whole. The model sees only its beginning at first, does not recognise it and would start again. Without words, everything that fits
    /// can come, but white space alone only if `space` says so. Mostly it would only put it off: the model wants the same word again after it, and in the end it writes blank lines without end.
    struct Instead {
        var words: [[UInt8]] = [], space = true
        func allows(_ b: [UInt8]) -> Bool { words.isEmpty ? space || b.contains { $0 > 32 } : words.contains { $0.starts(with: b) } }
        mutating func wrote(_ b: [UInt8]) { words = words.filter { $0.starts(with: b) }.map { Array($0.dropFirst(b.count)) }; if words.contains(where: \.isEmpty) { words = [] }; space = true }
    }
    /// The part of it that still has to come
    var instead = Instead()
    /// The next word of it, if there is only one way to write it
    var owed: Int? { guard instead.words.count == 1, let i = tokenizer.encode(String(decoding: instead.words[0], as: UTF8.self), marks: false).first, instead.words[0].starts(with: tokenizer.bytes(of: i)) else { return nil }; return i }
    /// What a word that does not fit there means. If a comma or a bracket comes after a quote, the text is over. Otherwise the model forgot a backslash: before a quote as in `"oldText": "port": 80`, for a line
    /// break, or before another one as in `\d`. It gets that backslash and not two, because the second one would be part of the text. The rest of the word comes, too. Without it, the model would want the same word
    /// again, and that without end. Outside of a text, and after its end, it often forgets the brackets before a comma, and sometimes the quote that begins a text. If that text has a line of its own, the blanks
    /// there belong to it, because the model indents it as it is in the file.
    ///
    /// Nil if nothing can stand in for it, because whatever fits would be another value, and nobody could see that: 3 for `3 * 24`, or Monday for Saturday where the schema lists the days from Monday to Friday. The word
    /// stays then, and the program can refuse what it gets, which is a string if it is not JSON. If a finished number comes before the word, the model has only forgotten a comma or a bracket. Then the number is over, and
    /// no other digit can come.
    func meaning(of token: Int) -> Instead? {
        guard let call else { return Instead() }; let b = tokenizer.bytes(of: token), end = call.endOfText(b), indent = call.indent, start = indent == nil ? Array(b.prefix { $0 == 32 }) : []
        let text = b.contains(92) || call.inListedText ? nil : start + [34] + Guide.escaped(((indent ?? []) + b[start.count...])[...])        // with the quote before it
        if end == nil, let x = call.closing(before: b) ?? constant(token) ?? text.flatMap({ call.allows($0) ? $0 : nil }) { return Instead(words: [x]) }
        if isOwn(token) || token >= Tokenizer.marks && call.mustStay(b) { return nil }
        guard let (i, open) = end else {
            if let text, call.follows(text) { return Instead(words: [text]) }
            return Instead(words: call.inNumber ? Array(" \n,]}".utf8).map { [$0] } : [], space: !call.allows([10]))      // where no line break can come, a blank belongs to a name
        }
        let first = Array(b[..<i]), more = Guide.escaped(b[i...])
        if b[i] == 34, !open {
            if !call.inText, first.last == 34, b[i...].starts(with: [34, 34]) { return Instead(words: [first + Guide.escaped(b[(i - 1)...])]) }     // all three quotes of `"""` belong to the text, and the one before them is missing
            var c = call; c.add(first + [34]); if c.seemsToEnd(before: b[(i + 1)...]) { return Instead(words: [first + [34] + (c.closing(before: b[(i + 1)...]) ?? [])]) }
        }
        if b[i] == 36 || b[i] == 39, first.last == 92 { return Instead(words: [first.dropLast() + more, first + [92] + more]) }                     // `\$` and `\'` are written for the sign with and without a backslash
        return Instead(words: [first + (open ? [92] : []) + more])
    }
    /// Whether a word that does not fit the schema begins a text of the model's own where the schema lists values, or goes on with one
    func isOwn(_ token: Int) -> Bool { token >= Tokenizer.marks && call?.follows(tokenizer.bytes(of: token)) == true }
    /// The same word as JSON has it if it is `None`, `True` or `False` and can stand here. The model sometimes writes that as Python does, because the template does so, too.
    func constant(_ token: Int) -> [UInt8]? {
        guard let call, !call.inText else { return nil }; let b = tokenizer.bytes(of: token), blanks = Array(b.prefix { $0 == 32 })
        guard let c = ["None": "null", "True": "true", "False": "false"][String(decoding: b[blanks.count...], as: UTF8.self)], call.allows(blanks + c.utf8) else { return nil }; return blanks + c.utf8
    }
    /// The bytes of a word as they stand in a text, with the backslashes that they lack: up to the next backslash, or to a quote at the end, which the next word has to explain
    private static func escaped(_ b: ArraySlice<UInt8>) -> [UInt8] {
        let rest = b.dropFirst(), all = b.prefix(1) + (rest.last == 34 ? rest.dropLast() : rest).prefix { $0 != 92 }
        return all.flatMap { $0 < 128 ? Array(JSON.string(String(UnicodeScalar($0))).compact.utf8.dropFirst().dropLast()) : [$0] }
    }
    /// If the open text may be over already and only lack its quote: whether it is, if this word comes next
    func isOver(_ token: Int) -> Bool? { call?.isOver(tokenizer.bytes(of: token)) }
    /// Whether this word ends a text there and nothing more, or ends with a line break, which cannot stand in a text, or with `\u`, which needs four digits. Then only the next word shows whether that is meant, or a
    /// backslash is missing.
    func doubts(_ token: Int) -> Bool {
        let b = tokenizer.bytes(of: token); if instead.words.isEmpty, b.last == 117, call?.needsDigits(after: b) == true { return true }
        guard instead.words.isEmpty, b.last == 34 || b.last == 10, let (i, escaped) = call?.endOfText(b) else { return false }; return i == b.count - 1 && !escaped
    }
    /// Whether it is meant if `next` is what the model would write after such a word: the text is over or, after a line break, the whole value. `</` is not enough for that, because `</div>` can begin a line of the
    /// text, too. The brackets that are missing have to be in the text already.
    func endsText(_ token: Int, before next: Int) -> Bool {
        let a = tokenizer.bytes(of: token), b = tokenizer.bytes(of: next); if next < Tokenizer.marks { return true }; var c = call!; if a.last == 117 { c.add(a); return c.allows(b) }
        if a.last == 10 { c.add(Array(a.dropLast())); return Guide.endsValue(b) && c.hasBracketInText }; c.add(a); return c.seemsToEnd(before: b) || c.allows(b)
    }
    /// The same word with the backslash
    func inside(_ token: Int) -> Instead { var b = tokenizer.bytes(of: token); let last = b.removeLast(); return Instead(words: [b + [92, last == 10 ? 110 : last]]) }
    /// Whether the model wants to end a list or an object with this word although it is not complete. It has made a mistake then that nobody could see at that time, and if it simply had to go on, it could write
    /// blank lines and new items without end.
    func endsEarly(_ token: Int) -> Bool { guard let call, call.isOpen else { return false }; return token == OutputParser.callEnd || Dory.ends.contains(token) || !call.inText && Guide.endsValue(tokenizer.bytes(of: token)) }
    /// The word that comes instead: a bracket, if the model has only forgotten the brackets at the end. Nil if the value has to end as it is. That is so if a missing bracket is at the end of the last text,
    /// because then the model probably forgot the quote that ends this text. If the guide put the bracket in, a program would get a list that looks right with a wrong text in it. Without it, it can see that
    /// the list is broken.
    var bracket: Int? { call?.bracket.flatMap { tokenizer.encode(String(UnicodeScalar($0)), marks: false).first } }
    /// Whether a word is the start of `</parameter>`. The model begins it with `</`.
    private static func endsValue(_ b: [UInt8]) -> Bool { b.count > 1 && zip(b, "</parameter>".utf8).allSatisfy { $0 == $1 } }
    func allows(_ token: Int) -> Bool {
        guard active else { return true }; let ends = Dory.ends.contains(token), b = tokenizer.bytes(of: token), isWord = token >= Tokenizer.marks && !b.isEmpty
        if isWord, !instead.allows(b) { return false }
        if let call { return ends || token == OutputParser.callEnd ? call.complete : (isWord || call.isText) && call.allows(b) }
        if ends { return json!.complete }; if !tools.isEmpty, !started, token == OutputParser.callStart { return instead.space }
        return isWord && json!.allows(b)
    }
    /// The likeliest of all tokens that may come next. The first byte rules out most of them.
    func best(_ scores: UnsafePointer<Float>) -> (id: Int, score: Float) {
        let first = (0..<256).map { b in call?.allows([UInt8(b)]) ?? json?.allows([UInt8(b)]) ?? true }; var best = (id: Dory.ends.min()!, score: -Float.infinity)
        for id in 0..<Dory.words where scores[id] > best.score && (id < Tokenizer.marks || tokenizer.bytes(of: id).first.map { first[Int($0)] } == true) && allows(id) { best = (id, scores[id]) }
        return best
    }
    mutating func wrote(_ token: Int) {
        if call != nil { let b = tokenizer.bytes(of: token); instead.wrote(b); if token == OutputParser.callEnd { call = nil } else { call!.add(b) }; return }
        instead = Instead(); if token == OutputParser.callStart, !tools.isEmpty { call = CallGuide(tools); if place == .inside { place = .free }; return }      // a call instead of the answer, or one from the reasoning
        switch place {
        case .before: if token == OutputParser.thinkEnd { place = .inside }
        case .inside: if !Dory.ends.contains(token) { let b = tokenizer.bytes(of: token); started = started || b.contains { $0 > 32 }; json!.add(b) }
        case .free: break
        }
    }
}
