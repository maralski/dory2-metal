// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A function the model may ask for. `parameters` is a JSON schema.
public struct Tool: Sendable, Equatable {
    public var name: String, description: String?, parameters: JSON?, more: [JSON.Member]
    /// `more` holds further members of the definition, such as `strict`; the model gets to see them.
    public init(name: String, description: String? = nil, parameters: JSON? = nil, more: [JSON.Member] = []) { self.name = name; self.description = description; self.parameters = parameters; self.more = more }
}
/// A function call the model asks for. `arguments` is an object.
public struct ToolCall: Sendable, Equatable {
    public var id: String, name: String, arguments: JSON
    public init(id: String = ToolCall.newID(), name: String, arguments: JSON) { self.id = id; self.name = name; self.arguments = arguments }
    public static func newID() -> String { "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24) }
}

/// A message of a conversation.
public struct Message: Sendable, Equatable {
    public enum Role: String, Sendable { case system, user, assistant, tool }
    public var role: Role, text: String
    /// What the model thought before an answer, and the tools it asked for. Only for `assistant`.
    public var reasoning: String?, calls: [ToolCall]
    public init(_ role: Role, _ text: String, reasoning: String? = nil, calls: [ToolCall] = []) { self.role = role; self.text = text; self.reasoning = reasoning; self.calls = calls }
}

/// The text in which the model expects a conversation: NVIDIA's chat template, written out.
///
/// The parts say which marks are real. `<|im_start|>` in a web page that a tool returned is only text and cannot start a message of its own.
public struct Prompt: Sendable, Equatable {
    public enum Part: Sendable, Equatable { case marks(String), text(String) }
    public private(set) var parts: [Part] = []
    /// Whether the model may choose, or has to call some function or a certain one. If it has to, it does so without thinking first.
    public enum Call: Sendable, Equatable { case free, some, function(String)
        /// What the answer starts with
        var start: String { switch self { case .free: ""; case .some: "<function="; case .function(let n): "<function=\(n)>\n" } }
    }
    public var string: String { parts.map { switch $0 { case .marks(let s), .text(let s): return s } }.joined() }

    /// The conversation up to where the model's next answer starts. With `think`, the model first thinks and then answers, after `</think>`. What it
    /// thought before the last question is left out. `briefly` asks for less thinking.
    public init(_ messages: [Message], tools: [Tool] = [], think: Bool = true, briefly: Bool = false, call: Call = .free) {
        var rest = messages[...], system = ""; if let m = rest.first, m.role == .system { system = m.text; rest = rest.dropFirst() }
        marks("<|im_start|>system\n"); text(system); if !tools.isEmpty { if !system.isEmpty { marks("\n\n") }; text(Prompt.describe(tools)); marks(Prompt.howToCall) }; marks("<|im_end|>\n")
        let list = Array(rest), last = list.lastIndex { $0.role == .user } ?? -1
        for (i, m) in list.enumerated() {
            switch m.role {
            case .system, .user:
                marks("<|im_start|>\(m.role.rawValue)\n"); text(m.text); if briefly, i == last { text("\n\n{reasoning effort: efficient}") }; marks("<|im_end|>\n")
            case .tool:
                if i > 0, list[i - 1].role != .tool { marks("<|im_start|>user\n") }                                       // answers to several calls share a message
                marks("<tool_response>\n"); text(m.text); marks("\n</tool_response>\n"); if i == list.count - 1 || list[i + 1].role != .tool { marks("<|im_end|>\n") }
            case .assistant:
                marks("<|im_start|>assistant\n"); answer(m, old: i < last); marks("<|im_end|>\n")
            }
        }
        marks("<|im_start|>assistant\n" + (think && call == .free ? "<think>\n" : "<think></think>"))
        if call != .free { marks("<tool_call>\n"); text(call.start) }
    }
    /// `old`: before the last question
    private mutating func answer(_ m: Message, old: Bool) {
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        var thought = "", said = m.text
        if let r = m.reasoning, !trimmed(r).isEmpty { thought = "<think>\n" + r + "</think>" }
        else if said.contains("<think>") || said.contains("</think>") { if let end = said.range(of: "</think>", options: .backwards) { thought = String(said[..<end.upperBound]); said = String(said[end.upperBound...]) } }
        else { thought = "<think></think>" }
        if old, !thought.isEmpty { thought = "<think></think>" }
        if thought.isEmpty { said = trimmed(said) } else if !old || m.calls.isEmpty { while let c = said.unicodeScalars.last, CharacterSet.whitespacesAndNewlines.contains(c) { said.unicodeScalars.removeLast() } }
        marks(thought); text(said)
        guard !m.calls.isEmpty else { return }
        marks("\n")
        for c in m.calls {
            marks("<tool_call>\n"); text("<function=\(c.name)>\n")
            for a in c.arguments.object ?? [] { text("<parameter=\(a.key)>\n\(Prompt.plain(a.value))\n</parameter>\n") }
            text("</function>\n"); marks("</tool_call>\n")
        }
    }
    private mutating func marks(_ s: String) { if s.isEmpty { return }; if case .marks(let a)? = parts.last { parts[parts.count - 1] = .marks(a + s) } else { parts.append(.marks(s)) } }
    private mutating func text(_ s: String) { if s.isEmpty { return }; if case .text(let a)? = parts.last { parts[parts.count - 1] = .text(a + s) } else { parts.append(.text(s)) } }

    /// A value as the template writes it: lists and objects as JSON, the others as Python prints them.
    private static func plain(_ v: JSON) -> String {
        switch v { case .string(let s): return s; case .bool(let b): return b ? "True" : "False"; case .null: return "None"; case .number(let n): return JSON.python(n); case .array, .object: return v.spaced }
    }
    private static func others(_ m: [JSON.Member], except known: Set<String>) -> String { m.filter { !known.contains($0.key) }.map { "\n<\($0.key)>\(plain($0.value))</\($0.key)>" }.joined() }

    private static func describe(_ tools: [Tool]) -> String {
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        var out = "# Tools\n\nYou have access to the following functions:\n\n<tools>"
        for t in tools {
            out += "\n<function>\n<name>\(t.name)</name>"; if let d = t.description { out += "\n<description>\(trimmed(d))</description>" }
            out += "\n<parameters>"
            for p in t.parameters?["properties"]?.object ?? [] {
                out += "\n<parameter>\n<name>\(p.key)</name>"; let f = p.value.object ?? []
                if let v = p.value["type"] { out += "\n<type>\(plainList(v))</type>" }
                if let v = p.value["description"] { out += "\n<description>\(trimmed(plain(v)))</description>" }
                if let v = p.value["enum"] { out += "\n<enum>\(v.spaced)</enum>" }
                out += others(f, except: ["name", "type", "description", "enum"]) + "\n</parameter>"
            }
            out += others(t.parameters?.object ?? [], except: ["type", "properties", "required"])
            if let r = t.parameters?["required"] { out += "\n<required>\(r.spaced)</required>" }
            out += "\n</parameters>" + others(t.more, except: ["type", "name", "description", "parameters"]) + "\n</function>"
        }
        return out + "\n</tools>\n\n"
    }
    /// The model learned these words with the marks in them being real ones.
    private static let howToCall = "If you choose to call a function ONLY reply in the following format with NO suffix:\n\n<tool_call>\n<function=example_function_name>\n<parameter=example_parameter_1>\nvalue_1\n</parameter>\n<parameter=example_parameter_2>\nThis is the value for the second parameter\nthat can span\nmultiple lines\n</parameter>\n</function>\n</tool_call>\n\n<IMPORTANT>\nReminder:\n- Function calls MUST follow the specified format: an inner <function=...></function> block must be nested within <tool_call></tool_call> XML tags\n- Required parameters MUST be specified\n- You may provide optional reasoning for your function call in natural language BEFORE the function call, but NOT after\n- If there is no function call available, answer the question like normal with your current knowledge and do not tell the user about function calls\n</IMPORTANT>"
    /// A list of types is printed as Python prints a list.
    private static func plainList(_ v: JSON) -> String { if case .array(let a) = v { return "[" + a.map { $0.string.map { "'\($0)'" } ?? plain($0) }.joined(separator: ", ") + "]" }; return plain(v) }
}

extension Tokenizer {
    public func encode(_ prompt: Prompt) -> [Int] { encode(prompt.parts.map { switch $0 { case .marks(let s): return (s, true); case .text(let s): return (s, false) } }) }
}

/// Sorts what the model writes into reasoning, answer and function calls, as it comes.
struct OutputParser {
    enum Piece: Equatable { case reasoning(String), text(String), call(ToolCall) }
    static let thinkStart = 12, thinkEnd = 13, callStart = 14, callEnd = 15
    private enum Place { case reasoning, text, call }
    private var place: Place, stream: Tokenizer.Stream, raw = "", space = "", said = false
    private let tools: [Tool]

    /// `tools`: without any, the marks of a call are ordinary text.
    init(_ t: Tokenizer, thinking: Bool, tools: [Tool], call: Prompt.Call = .free) { stream = t.stream(); place = call != .free ? .call : thinking ? .reasoning : .text; self.tools = tools; raw = call.start }

    mutating func add(_ token: Int) -> [Piece] {
        switch (place, token) {
        case (.reasoning, OutputParser.thinkEnd): defer { place = .text }; return pieces(stream.rest())
        case (.text, OutputParser.thinkStart) where !said: place = .reasoning; return []
        case (.text, OutputParser.thinkEnd) where !said: return []
        case (.reasoning, OutputParser.callStart) where !tools.isEmpty, (.text, OutputParser.callStart) where !tools.isEmpty:
            let p = pieces(stream.rest()); place = .call; raw = ""; space = ""; return p                       // white space before a call is dropped
        case (.call, OutputParser.callEnd): raw += stream.rest(); return finishCall()
        default: return pieces(stream.add(token))
        }
    }
    /// What is left when the model has stopped.
    mutating func end() -> [Piece] {
        let p = pieces(stream.rest()); if place == .call { return p + finishCall() }
        defer { space = "" }; return p
    }
    private mutating func finishCall() -> [Piece] {
        place = .text; space = ""; defer { raw = "" }
        if let c = OutputParser.call(raw, tools) { return [.call(c)] }
        return raw.isEmpty ? [] : [.text("<tool_call>" + raw)]
    }
    private mutating func pieces(_ s: String) -> [Piece] {
        if s.isEmpty { return [] }
        switch place {
        case .reasoning: return [.reasoning(s)]
        case .call: raw += s; return []
        case .text:                                                  // white space at the start and the end of an answer is held back
            let t = space + s; var end = t.endIndex; while end > t.startIndex, t[t.index(before: end)].isWhitespace { end = t.index(before: end) }
            if end == t.startIndex { space = said ? t : ""; return [] }
            let start = said ? t.startIndex : t.firstIndex { !$0.isWhitespace }!; space = String(t[end...]); said = true; return [.text(String(t[start..<end]))]
        }
    }

    /// Reads `<function=NAME> <parameter=KEY> VALUE </parameter> ... </function>`. The values are plain text; the tool's schema says what they are.
    static func call(_ raw: String, _ tools: [Tool]) -> ToolCall? {
        guard let f = raw.range(of: "<function="), let close = raw[f.upperBound...].firstIndex(of: ">") else { return nil }
        let name = raw[f.upperBound..<close].trimmingCharacters(in: .whitespacesAndNewlines); if name.isEmpty { return nil }
        let tool = tools.first { $0.name == name }; var rest = raw[raw.index(after: close)...], members: [JSON.Member] = []
        if let end = rest.range(of: "</function>", options: .backwards) { rest = rest[..<end.lowerBound] }
        while let p = rest.range(of: "<parameter="), let end = rest[p.upperBound...].firstIndex(of: ">") {
            let key = rest[p.upperBound..<end].trimmingCharacters(in: .whitespacesAndNewlines), after = rest[rest.index(after: end)...]
            // a value can itself contain "</parameter>"; it ends at the last one before the next parameter
            let next = after.range(of: "\n<parameter=")?.lowerBound ?? after.endIndex, span = after[..<next], stop = span.range(of: "</parameter>", options: .backwards)?.lowerBound ?? span.endIndex
            var v = span[..<stop]; if v.hasPrefix("\n") { v = v.dropFirst() }; if v.hasSuffix("\n") { v = v.dropLast() }
            members.removeAll { $0.key == key }; members.append(.init(key, value(String(v), tool?.parameters?["properties"]?[key]))); rest = after[next...]
        }
        return ToolCall(name: name, arguments: .object(members))
    }
    /// Turns text into the kind of value the schema asks for. Text that does not fit stays text.
    static func value(_ s: String, _ schema: JSON?) -> JSON {
        func kinds(_ x: JSON?) -> Set<String> {
            guard let x else { return [] }; var k: Set<String> = []
            if let t = x["type"] { if let one = t.string { k.insert(one) }; for one in t.array ?? [] { if let s = one.string { k.insert(s) } } }
            for n in ["anyOf", "oneOf", "allOf"] { for y in x[n]?.array ?? [] { k.formUnion(kinds(y)) } }
            if k.isEmpty { for e in x["enum"]?.array ?? [] { switch e { case .string: k.insert("string"); case .number: k.insert("number"); case .bool: k.insert("boolean"); default: break } } }
            return k
        }
        let k = kinds(schema), t = s.trimmingCharacters(in: .whitespacesAndNewlines), low = t.lowercased()
        if k.contains("null"), ["null", "none"].contains(low) { return .null }
        if k.contains("boolean"), ["true", "false"].contains(low) { return .bool(low == "true") }
        if k.contains("integer") || k.contains("number"), let v = try? JSON(parsing: t), case .number = v { return v }
        if k.contains("object") || k.contains("array") || (k.isEmpty && schema != nil && (t.hasPrefix("{") || t.hasPrefix("["))), let v = try? JSON(parsing: t) { switch v { case .object, .array: return v; default: break } }
        return .string(s)
    }
}
