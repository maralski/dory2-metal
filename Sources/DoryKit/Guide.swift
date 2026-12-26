// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// The form an answer must have.
public enum AnswerFormat: Sendable, Equatable {
    /// Any JSON object
    case json
    /// JSON that fits a JSON schema. Members come in the order of the schema. `pattern`, `format` and limits on lengths and numbers are not enforced.
    case schema(JSON)
}

/// Follows JSON byte by byte and says what may come next. Where a schema leaves several possibilities open, all of them are followed at once.
struct JSONGuide {
    /// What a schema allows at one place
    indirect enum Node {
        case any, text, number(whole: Bool), literal([UInt8]), either([Node]), list(Node, ClosedRange<Int>), object([Member], others: Node?), named(String)
        struct Member { let key: [UInt8], value: Node, needed: Bool }
    }
    private enum Frame {
        case value(Node)
        case literal([UInt8], Int)
        case string(escape: Int)                                      // 0: none, 1: after \, 2 to 5: hex digits to come + 1
        case number(Digits, whole: Bool)
        case list(Node, ClosedRange<Int>, count: Int, open: Bool)     // `open`: a comma was read, so an item has to follow
        case object([Node.Member], others: Node?, next: Int, count: Int, open: Bool)
        case key([(Int, [UInt8])], at: Int, [Node.Member], others: Node?, count: Int)
        case anyKey(Node, escape: Int), colon(Node)
    }
    private enum Digits { case minus, zero, whole, dot, fraction, e, sign, exponent; var done: Bool { switch self { case .zero, .whole, .fraction, .exponent: true; default: false } } }
    private struct State { var stack: [Frame], space = 0 }            // the last frame is the innermost
    private static let mostSpace = 60, mostStates = 64

    private let names: [String: Node]; private var states: [State]

    init(_ f: AnswerFormat) throws {
        switch f {
        case .json: names = [:]; states = [State(stack: [.value(.object([], others: .any))])]
        case .schema(let s): var b = Builder(root: s); let n = try b.node(s); try b.checkCircles(); names = b.names; states = [State(stack: [.value(n)])]
        }
    }
    /// Whether the answer may end here
    var complete: Bool { states.contains { $0.stack.isEmpty || $0.stack.count == 1 && { if case .number(let d, _) = $0 { return d.done }; return false }($0.stack[0]) } }
    func allows(_ bytes: [UInt8]) -> Bool { var s = states; for b in bytes { s = JSONGuide.next(s, b, names); if s.isEmpty { return false } }; return true }
    /// Which bytes may come next
    var firstBytes: [Bool] { (0..<256).map { !JSONGuide.next(states, UInt8($0), names).isEmpty } }
    mutating func add(_ bytes: [UInt8]) { for b in bytes { states = JSONGuide.next(states, b, names) } }

    private static func next(_ s: [State], _ b: UInt8, _ names: [String: Node]) -> [State] {
        var out: [State] = []; for x in s { step(x, b, names, &out) }; if out.count > mostStates { out.removeLast(out.count - mostStates) }; return out
    }
    private static func step(_ s: State, _ b: UInt8, _ names: [String: Node], _ out: inout [State]) {
        guard let top = s.stack.last else { return }                  // nothing may follow the end
        var x = s; x.space = 0
        func become(_ f: Frame) { x.stack[x.stack.count - 1] = f; out.append(x) }
        func pop() { x.stack.removeLast(); out.append(x) }
        func into(_ then: Frame, _ f: Frame, now: Bool = false) { x.stack[x.stack.count - 1] = then; x.stack.append(f); if now { step(x, b, names, &out) } else { out.append(x) } }
        func space() -> Bool { guard b == 32 || b == 10 || b == 13 || b == 9 else { return false }; if s.space < mostSpace { x.space = s.space + 1; out.append(x) }; return true }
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
            if space() { return }
            switch n {
            case .named(let name): if let m = names[name] { x.stack[x.stack.count - 1] = .value(m); step(x, b, names, &out) }
            case .either(let all): for m in all { var y = x; y.stack[y.stack.count - 1] = .value(m); step(y, b, names, &out) }
            case .any:
                let m: Node? = switch b { case UInt8(ascii: "{"): .object([], others: .any); case UInt8(ascii: "["): .list(.any, 0...Int.max); case 34: .text; case UInt8(ascii: "t"): .literal(Array("true".utf8)); case UInt8(ascii: "f"): .literal(Array("false".utf8)); case UInt8(ascii: "n"): .literal(Array("null".utf8)); default: .number(whole: false) }
                x.stack[x.stack.count - 1] = .value(m!); step(x, b, names, &out)
            case .text: if b == 34 { become(.string(escape: 0)) }
            case .literal(let w): if w[0] == b { if w.count == 1 { pop() } else { become(.literal(w, 1)) } }
            case .number(let whole): if b == UInt8(ascii: "-") { become(.number(.minus, whole: whole)) } else if b == 48 { become(.number(.zero, whole: whole)) } else if (49...57).contains(b) { become(.number(.whole, whole: whole)) }
            case .list(let item, let r): if b == UInt8(ascii: "[") { become(.list(item, r, count: 0, open: false)) }
            case .object(let m, let others): if b == UInt8(ascii: "{") { become(.object(m, others: others, next: 0, count: 0, open: false)) }
            }
        case .literal(let w, let i): if w[i] == b { if i + 1 == w.count { pop() } else { become(.literal(w, i + 1)) } }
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
            let rest = m[next...], must = rest.firstIndex { $0.needed }
            if b == UInt8(ascii: "}") { if !open, must == nil { pop() } }
            else if b == UInt8(ascii: ",") { if !open, count > 0, !rest.isEmpty || others != nil { become(.object(m, others: others, next: next, count: count, open: true)) } }
            else if b == 34, open || count == 0 {                     // the members up to the next one that is needed
                let may = rest.indices.filter { $0 <= must ?? .max }.map { ($0, m[$0].key) }
                if !may.isEmpty { var y = x; y.stack[y.stack.count - 1] = .key(may, at: 1, m, others: others, count: count); out.append(y) }
                if must == nil, let others { into(.object(m, others: others, next: m.count, count: count + 1, open: false), .anyKey(others, escape: 0)) }
            }
        case .key(let may, let at, let m, let others, let count):
            let left = may.filter { $0.1[at] == b }; guard !left.isEmpty else { return }
            if let (i, _) = left.first(where: { $0.1.count == at + 1 }) { into(.object(m, others: others, next: i + 1, count: count + 1, open: false), .colon(m[i].value)) } else { become(.key(left, at: at + 1, m, others: others, count: count)) }
        }
    }

    private struct Builder {
        let root: JSON; var names: [String: Node] = [:]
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
            if let c = s["const"] { return .literal(Array(c.compact.utf8)) }
            if let e = s["enum"]?.array { guard !e.isEmpty else { throw DoryError.text("an empty enum in the schema") }; return .either(e.map { .literal(Array($0.compact.utf8)) }) }
            for k in ["anyOf", "oneOf"] { if let a = s[k]?.array { guard !a.isEmpty else { throw DoryError.text("an empty \(k) in the schema") }; return .either(try a.map { try node($0) }) } }
            if let a = s["allOf"]?.array { guard a.count == 1 else { throw DoryError.text("allOf with several schemas is not supported") }; return try node(a[0]) }
            if let kinds = s["type"]?.array { return .either(try kinds.map { k in try node(.object(members.map { $0.key == "type" ? .init("type", k) : $0 })) }) }
            switch s["type"]?.string ?? (s["properties"] != nil ? "object" : s["items"] != nil ? "array" : "any") {
            case "string": return .text
            case "number": return .number(whole: false)
            case "integer": return .number(whole: true)
            case "boolean": return .either([.literal(Array("true".utf8)), .literal(Array("false".utf8))])
            case "null": return .literal(Array("null".utf8))
            case "array": let low = max(0, s["minItems"]?.int ?? 0); return .list(try s["items"].map { try node($0) } ?? .any, low...max(low, s["maxItems"]?.int ?? .max))
            case "object":
                let needed = Set((s["required"]?.array ?? []).compactMap(\.string)), m = try (s["properties"]?.object ?? []).map { Node.Member(key: Array(JSON.string($0.key).compact.utf8), value: try node($0.value), needed: needed.contains($0.key)) }
                let more = s["additionalProperties"]; return .object(m, others: try more == .bool(false) ? nil : more?.object != nil ? node(more!) : m.isEmpty || more == .bool(true) ? .any : nil)
            case "any": return .any
            case let t: throw DoryError.text("the schema has the unknown type '\(t)'")
            }
        }
    }
}

/// Keeps what the model writes to the form that was asked for. The reasoning before the answer stays free, and so does a function call instead of an answer.
struct Guide {
    private enum Place { case before, inside, free }
    private var place: Place, json: JSONGuide, first: [Bool] = []; private let tokenizer: Tokenizer, calls: Bool
    init(_ f: AnswerFormat, _ t: Tokenizer, thinking: Bool, calls: Bool) throws { json = try JSONGuide(f); tokenizer = t; self.calls = calls; place = thinking ? .before : .inside; first = json.firstBytes; started = false }
    private var started: Bool
    var active: Bool { place == .inside }
    func allows(_ token: Int) -> Bool {
        guard place == .inside else { return true }
        if Dory.ends.contains(token) { return json.complete }; if calls, !started, token == OutputParser.callStart { return true }
        let b = tokenizer.bytes(of: token); return token >= Tokenizer.marks && !b.isEmpty && first[Int(b[0])] && json.allows(b)
    }
    mutating func wrote(_ token: Int) {
        switch place {
        case .before: if token == OutputParser.thinkEnd { place = .inside }
        case .inside: if token == OutputParser.callStart { place = .free; return }; if Dory.ends.contains(token) { return }; started = true; json.add(tokenizer.bytes(of: token)); first = json.firstBytes
        case .free: break
        }
    }
}
