// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A JSON value whose objects keep their order. The model reads tool definitions in the order in which they were written, and
/// Foundation's parser does not keep it. Numbers stay as they were spelled.
public enum JSON: Sendable, Equatable {
    case null, bool(Bool), number(String), string(String), array([JSON]), object([Member])
    public struct Member: Sendable, Equatable { public var key: String, value: JSON; public init(_ key: String, _ value: JSON) { self.key = key; self.value = value } }

    public subscript(_ key: String) -> JSON? { if case .object(let m) = self { return m.last { $0.key == key }?.value }; return nil }
    /// The value of a key, unless it is missing or null.
    public func given(_ key: String) -> JSON? { if let v = self[key], v != .null { return v }; return nil }   // `$0 == .null ? nil : $0` would give back .null, as a JSON can be written nil
    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var double: Double? { if case .number(let n) = self, let d = Double(n), d.isFinite { return d }; return nil }
    public var int: Int? { if case .number(let n) = self { return Int(n) ?? Double(n).flatMap { Int(exactly: $0) } }; return nil }
    public var array: [JSON]? { if case .array(let a) = self { return a }; return nil }
    public var object: [Member]? { if case .object(let m) = self { return m }; return nil }

    // MARK: writing

    /// Without spaces, as APIs send it.
    public var compact: String { var s = ""; write(&s, ",", ":", python: false); return s }
    /// As Python's `json.dumps` spells it, which is how the model saw it in training.
    public var spaced: String { var s = ""; write(&s, ", ", ": ", python: true); return s }
    private func write(_ out: inout String, _ comma: String, _ colon: String, python: Bool) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .number(let n): out += python ? JSON.python(n) : n
        case .string(let s): JSON.quote(s, &out)
        case .array(let a): out += "["; for (i, x) in a.enumerated() { if i > 0 { out += comma }; x.write(&out, comma, colon, python: python) }; out += "]"
        case .object(let m): out += "{"; for (i, x) in m.enumerated() { if i > 0 { out += comma }; JSON.quote(x.key, &out); out += colon; x.value.write(&out, comma, colon, python: python) }; out += "}"
        }
    }
    private static func quote(_ s: String, _ out: inout String) { out += "\""; escape(s, &out); out += "\"" }
    /// What stands between the quotation marks. A long text can be written in several parts.
    static func escape(_ s: some StringProtocol, _ out: inout String) {
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{8}": out += "\\b"
            case "\u{C}": out += "\\f"
            case _ where u.value < 32: out += String(format: "\\u%04x", u.value)
            default: out.unicodeScalars.append(u)
            }
        }
    }
    /// Python's spelling of a number: whole numbers as they are, others in the shortest form that reads back the same.
    static func python(_ n: String) -> String {
        guard n.contains(where: { ".eE".contains($0) }), let d = Double(n), d.isFinite else { return n == "-0" ? "0" : n }
        if d == d.rounded(), abs(d) < 1e16 { return (d.sign == .minus && d == 0 ? "-0" : String(Int(d))) + ".0" }
        if abs(d) >= 1e-4, abs(d) < 1e16, !"\(d)".contains("e") { return "\(d)" }
        let p = "\(d)".split(separator: "e"); guard p.count == 2, let e = Int(p[1]) else { return "\(d)" }
        let digits = p[0].hasSuffix(".0") ? String(p[0].dropLast(2)) : String(p[0]); return digits + (e < 0 ? "e-" : "e+") + (abs(e) < 10 ? "0" : "") + String(abs(e))
    }

    // MARK: reading

    public struct Mistake: Error, LocalizedError { public var at: Int, what: String; public var errorDescription: String? { "invalid JSON at byte \(at): \(what)" } }

    public init(_ data: Data) throws { self = try data.withUnsafeBytes { try JSON.read($0) } }
    public init(parsing text: String) throws { var t = text; self = try t.withUTF8 { try JSON.read(UnsafeRawBufferPointer($0)) } }
    private static func read(_ b: UnsafeRawBufferPointer) throws -> JSON {
        var r = Reader(b: b); r.space(); let v = try r.value(0); r.space(); guard r.i == b.count else { throw r.mistake("text after the end") }; return v
    }

    private struct Reader {
        let b: UnsafeRawBufferPointer; var i = 0
        func mistake(_ what: String) -> Mistake { Mistake(at: i, what: what) }
        var next: UInt8? { i < b.count ? b[i] : nil }
        mutating func space() { while let c = next, c == 32 || c == 10 || c == 13 || c == 9 { i += 1 } }
        mutating func take(_ word: StaticString, _ v: JSON) throws -> JSON {
            let n = word.utf8CodeUnitCount; guard i + n <= b.count, memcmp(b.baseAddress! + i, word.utf8Start, n) == 0 else { throw mistake("unexpected character") }; i += n; return v
        }
        mutating func value(_ depth: Int) throws -> JSON {
            guard depth < 200 else { throw mistake("nested too deeply") }
            guard let c = next else { throw mistake("unexpected end") }
            switch c {
            case UInt8(ascii: "{"):
                i += 1; space(); var m: [Member] = []; if next == UInt8(ascii: "}") { i += 1; return .object(m) }
                while true {
                    guard next == UInt8(ascii: "\"") else { throw mistake("expected a key") }
                    let k = try text(); space(); guard next == UInt8(ascii: ":") else { throw mistake("expected a colon") }
                    i += 1; space(); m.append(Member(k, try value(depth + 1))); space()
                    if next == UInt8(ascii: ",") { i += 1; space() } else if next == UInt8(ascii: "}") { i += 1; return .object(m) } else { throw mistake("expected , or }") }
                }
            case UInt8(ascii: "["):
                i += 1; space(); var a: [JSON] = []; if next == UInt8(ascii: "]") { i += 1; return .array(a) }
                while true {
                    a.append(try value(depth + 1)); space()
                    if next == UInt8(ascii: ",") { i += 1; space() } else if next == UInt8(ascii: "]") { i += 1; return .array(a) } else { throw mistake("expected , or ]") }
                }
            case UInt8(ascii: "\""): return .string(try text())
            case UInt8(ascii: "t"): return try take("true", .bool(true))
            case UInt8(ascii: "f"): return try take("false", .bool(false))
            case UInt8(ascii: "n"): return try take("null", .null)
            default: return .number(try number())
            }
        }
        mutating func digits() -> Int { let s = i; while let c = next, (48...57).contains(c) { i += 1 }; return i - s }
        mutating func number() throws -> String {
            let s = i; if next == UInt8(ascii: "-") { i += 1 }
            let first = next, n = digits(); guard n > 0, n == 1 || first != 48 else { i = s; throw mistake("unexpected character") }
            if next == UInt8(ascii: ".") { i += 1; guard digits() > 0 else { throw mistake("expected a digit") } }
            if next == UInt8(ascii: "e") || next == UInt8(ascii: "E") { i += 1; if next == UInt8(ascii: "+") || next == UInt8(ascii: "-") { i += 1 }; guard digits() > 0 else { throw mistake("expected a digit") } }
            return String(decoding: b[s..<i], as: UTF8.self)
        }
        mutating func hex() throws -> UInt32 {
            guard i + 4 <= b.count, let v = UInt32(String(decoding: b[i..<i + 4], as: UTF8.self), radix: 16), !b[i..<i + 4].contains(UInt8(ascii: "+")) else { throw mistake("expected four hex digits") }; i += 4; return v
        }
        mutating func text() throws -> String {
            i += 1; var out: [UInt8] = []
            while true {
                let s = i; while let c = next, c != 34, c != 92, c >= 32 { i += 1 }
                out += b[s..<i]; guard let c = next else { throw mistake("a string does not end") }
                if c == 34 { i += 1; break }
                guard c == 92 else { throw mistake("a control character in a string") }
                i += 1; guard let e = next else { throw mistake("a string does not end") }; i += 1
                switch e {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(e)
                case UInt8(ascii: "n"): out.append(10)
                case UInt8(ascii: "t"): out.append(9)
                case UInt8(ascii: "r"): out.append(13)
                case UInt8(ascii: "b"): out.append(8)
                case UInt8(ascii: "f"): out.append(12)
                case UInt8(ascii: "u"):
                    var v = try hex()
                    if (0xD800..<0xDC00).contains(v), i + 6 <= b.count, b[i] == 92, b[i + 1] == UInt8(ascii: "u") { let back = i; i += 2; let low = try hex(); if (0xDC00..<0xE000).contains(low) { v = 0x10000 + (v - 0xD800) << 10 + (low - 0xDC00) } else { i = back } }
                    out += Array(String(Character(Unicode.Scalar(v) ?? "\u{FFFD}")).utf8)
                default: throw mistake("unknown escape")
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral s: String) { self = .string(s) }
    public init(integerLiteral n: Int) { self = .number(String(n)) }
    public init(floatLiteral d: Double) { self = .number("\(d)") }
    public init(booleanLiteral b: Bool) { self = .bool(b) }
    public init(arrayLiteral a: JSON...) { self = .array(a) }
    public init(dictionaryLiteral m: (String, JSON)...) { self = .object(m.map { Member($0, $1) }) }
    public init(nilLiteral: ()) { self = .null }
    public init(_ n: Int) { self = .number(String(n)) }
    public init(_ d: Double) { self = d.isFinite ? .number(d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : "\(d)") : .null }
    public init(_ s: String?) { self = s.map { .string($0) } ?? .null }
    /// An object without the members whose value is nil.
    public static func object(leavingOutNil m: KeyValuePairs<String, JSON?>) -> JSON { .object(m.compactMap { k, v in v.map { Member(k, $0) } }) }
}
