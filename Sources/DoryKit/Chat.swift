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
    fileprivate static func plain(_ v: JSON) -> String {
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
    /// A call comes in several pieces: that there is one, the JSON text of its arguments bit by bit, and at the end all of it.
    enum Piece: Equatable { case reasoning(String), text(String), calling(id: String, name: String), arguments(String), call(ToolCall) }
    static let thinkStart = 12, thinkEnd = 13, callStart = 14, callEnd = 15
    private enum Place { case reasoning, text, call }
    private var place: Place, stream: Tokenizer.Stream, reader: CallReader, space = "", said = false
    private let tools: [Tool]

    /// `tools`: without any, the marks of a call are ordinary text.
    init(_ t: Tokenizer, thinking: Bool, tools: [Tool], call: Prompt.Call = .free) { stream = t.stream(); place = call != .free ? .call : thinking ? .reasoning : .text; self.tools = tools; reader = CallReader(tools, start: call.start) }

    mutating func add(_ token: Int) -> [Piece] {
        switch (place, token) {
        case (.reasoning, OutputParser.thinkEnd): defer { place = .text }; return pieces(stream.rest())
        case (.text, OutputParser.thinkStart) where !said: place = .reasoning; return []
        case (.text, OutputParser.thinkEnd) where !said: return []
        case (.reasoning, OutputParser.callStart) where !tools.isEmpty, (.text, OutputParser.callStart) where !tools.isEmpty:
            let p = pieces(stream.rest()); place = .call; reader = CallReader(tools); space = ""; return p         // white space before a call is dropped
        case (.call, OutputParser.callEnd): return finishCall()
        default: return pieces(stream.add(token))
        }
    }
    /// Whether the model is in the middle of a call.
    var isInCall: Bool { place == .call }
    /// What is left when the model has stopped. `cut`: it has not ended its answer, the limit has stopped it.
    mutating func end(cut: Bool = false) -> [Piece] {
        if place == .call { if cut { place = .text; return reader.cut() }; return finishCall() }
        defer { space = "" }; return pieces(stream.rest())
    }
    private mutating func finishCall() -> [Piece] { place = .text; space = ""; return reader.add(stream.rest(), last: true) }
    private mutating func pieces(_ s: String) -> [Piece] {
        if s.isEmpty { return [] }
        switch place {
        case .reasoning: return [.reasoning(s)]
        case .call: return reader.add(s)
        case .text:                                                  // white space at the start and the end of an answer is held back
            let t = space + s; var end = t.endIndex; while end > t.startIndex, t[t.index(before: end)].isWhitespace { end = t.index(before: end) }
            if end == t.startIndex { space = said ? t : ""; return [] }
            let start = said ? t.startIndex : t.firstIndex { !$0.isWhitespace }!; space = String(t[end...]); said = true; return [.text(String(t[start..<end]))]
        }
    }

    /// Turns text into the kind of value the schema asks for. Text that does not fit stays text. `repair` is asked about lists and objects: whether something is missing in their JSON, or spelled in another way than the schema has it.
    static func value(_ s: String, _ schema: JSON?, repair: (String) -> String? = { _ in nil }) -> JSON {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines), low = t.lowercased(), k = kinds(schema, of: t)
        if k.contains("null"), ["null", "none"].contains(low) { return .null }
        if k.contains("boolean"), ["true", "false"].contains(low) { return .bool(low == "true") }
        if k.contains("integer") || k.contains("number"), let v = try? JSON(parsing: t), case .number = v { return v }
        if k.contains("object") || k.contains("array"), t.hasPrefix("{") || t.hasPrefix("["), let v = repair(s).flatMap({ try? JSON(parsing: $0) }) ?? (try? JSON(parsing: t)) { return v }
        return .string(s)
    }
    /// Whether a value that begins like this stays text, whatever follows. Otherwise it has to be complete before `value` can tell what it is.
    static func staysText(_ s: String, _ schema: JSON?) -> Bool {
        let k = kinds(schema), t = s.trimmingCharacters(in: .whitespacesAndNewlines), low = t.prefix(6).lowercased()
        func begins(_ words: [String]) -> Bool { words.contains { $0.hasPrefix(low) } }
        if k.contains("null"), begins(["null", "none"]) { return false }
        if k.contains("boolean"), begins(["true", "false"]) { return false }
        if k.contains("integer") || k.contains("number"), t.allSatisfy({ "+-.0123456789eE".contains($0) }) { return false }
        if k.contains("object") || k.contains("array"), t.isEmpty || t.hasPrefix("{") || t.hasPrefix("[") { return false }
        return true
    }
    /// The kinds of values that a schema allows, as far as it says: by a `type`, or without one by the values that an `enum` or a `const` lists. If no kind is named and some part lists no values either, a list or an
    /// object is possible, too.
    ///
    /// `t` is the text that is to become a value. If the schema allows `t` as text, because it lists it or takes any text, a listed value of another kind counts only if it is written just like `t`. So `5` is the number in
    /// `["5", 5]` and text in `["5", 6]`. `none` is text in `["none", null]`, and `None` is null there. Next to `{"type": "string"}`, `{"const": 0}` makes a number of `0`, but not of `12`.
    private static func kinds(_ x: JSON?, of t: String? = nil) -> Set<String> {
        let a = allowed(x); var k = a.kinds, listed = a.listed
        if let t, k.contains("string") || listed.contains(.string(t)) { listed = listed.filter { $0.compact == t || Prompt.plain($0) == t } } else if k.isEmpty, a.isOpen { k = ["object", "array"] }
        for v in listed { switch v { case .null: k.insert("null"); case .bool: k.insert("boolean"); case .number: k.insert("number"); case .string: k.insert("string"); case .array: k.insert("array"); case .object: k.insert("object") } }
        return k
    }
    /// The kinds that a schema names, the values that it lists, unless a `type` next to them or above already says what they are, and whether some part of it says neither
    private static func allowed(_ x: JSON?) -> (kinds: Set<String>, listed: [JSON], isOpen: Bool) {
        guard let x else { return ([], [], false) }; var k: Set<String> = [], listed: [JSON] = [], isOpen = false
        for n in ["anyOf", "oneOf", "allOf"] { for y in x[n]?.array ?? [] { let a = allowed(y); k.formUnion(a.kinds); listed += a.listed; isOpen = isOpen || a.isOpen } }
        if let t = x["type"] { if let one = t.string { k.insert(one) }; for one in t.array ?? [] { if let s = one.string { k.insert(s) } }; listed = [] }
        if x["$ref"] != nil { k.formUnion(["object", "array"]) }                                       // what it refers to is not known here; mostly an object
        if k.isEmpty { listed += x["const"].map { [$0] } ?? x["enum"]?.array ?? [] }
        return (k, listed, isOpen || k.isEmpty && listed.isEmpty)
    }
}

/// Reads a call while the model writes it: `<function=NAME> <parameter=KEY> VALUE </parameter> ... </function>`. The values are plain text; the tool's schema says what they are.
///
/// As soon as the name is there, the call is announced, and then the JSON text of its arguments is given out as far as it is certain, whatever follows. All pieces together are the JSON text of
/// the whole call. Only a parameter that comes twice is in them twice: the last value counts, but the first one is out by then. Most programs that read JSON take the last one, too.
///
/// Text without a name is no call and becomes ordinary text. That cannot happen to a call that was announced: whatever comes after the name can be read. What is no parameter is
/// left out, and if the model ends its answer in the middle of a value, the value ends there. If the limit stops it, the call stays unfinished; see `cut`.
struct CallReader {
    private let tools: [Tool], id = ToolCall.newID()
    private var name: String?, members: [JSON.Member] = [], json = ""
    /// The last character, all characters as long as there is no name, and what has come of a mark like `<parameter=KEY>`.
    private var raw: String, all = "", mark = ""
    private var call = Ending("</function>"), end = Ending("</parameter>", or: "<parameter=")
    /// The parameter that is being read: its value, the line breaks that wait, whether nothing of the value was there yet, and whether it is being given out already, as a string.
    private var key: String?, schema: JSON?, value = "", breaks = 0, isNew = true, isOut = false

    /// `start`: what the model did not write itself because it had to call something.
    init(_ tools: [Tool], start: String = "") { self.tools = tools; raw = start }

    /// What is certain now that `s` has come, too. `last`: nothing follows.
    mutating func add(_ s: String, last: Bool = false) -> [OutputParser.Piece] {
        raw += s; var out: [OutputParser.Piece] = []
        let ready = last ? raw[...] : raw.dropLast(); raw = String(raw[ready.endIndex...])         // the last character waits, as the next one can change it: a letter and an accent are one character
        for c in ready {
            if let name, !name.isEmpty { for x in call.add(c) { inside(x) }; continue }
            all.append(c); if name == nil, let n = word(after: "<function=", c) { name = n; if !n.isEmpty { out.append(.calling(id: id, name: n)) } }
        }
        guard let name, !name.isEmpty else { return last && !all.isEmpty ? [.text("<tool_call>" + all)] : [] }
        if last { for c in call.rest { inside(c) }; if key != nil { for c in end.rest { text(c) }; finish() }; json += members.isEmpty ? "{}" : "}" }
        else if key != nil, !isOut, OutputParser.staysText(value, schema) { isOut = true; json += "\""; JSON.escape(value, &json) }
        if !json.isEmpty { out.append(.arguments(json)); json = "" }
        if last { out.append(.call(ToolCall(id: id, name: name, arguments: .object(members)))) }; return out
    }
    /// What is left when the limit has stopped the model in the middle of the call: nothing that would end it. The whole call does not come, and its JSON text stays unfinished, as OpenAI and
    /// Anthropic leave it, too. What is out cannot be taken back, but no program may take it for a whole call. Codex 0.177 and Claude Code 2.1 run a call whose JSON text is closed even if the
    /// answer says that it was cut off, and half a file is written. They refuse one that is not closed, and so does whatever else reads JSON strictly.
    ///
    /// Some programs, pi among them, take no text at all for a call without arguments, so there is always the first brace. Without a complete name the call was never announced, and its beginning is no answer.
    func cut() -> [OutputParser.Piece] {
        if let name, !name.isEmpty { return members.isEmpty && key == nil ? [.arguments("{")] : [] }
        let start = "<function=", begun = (all + raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return name == nil && (start.hasPrefix(begun) || begun.hasPrefix(start)) ? [] : [.text("<tool_call>" + all + raw)]
    }
    /// The word in `<function=NAME>` or `<parameter=KEY>`, once its ">" has come.
    private mutating func word(after start: String, _ c: Character) -> String? {
        if c == ">", mark.hasPrefix(start) { defer { mark = "" }; return mark.dropFirst(start.count).trimmingCharacters(in: .whitespacesAndNewlines) }
        mark.append(c); if !mark.hasPrefix(start), !start.hasPrefix(mark) { mark = c == "<" ? "<" : "" }; return nil
    }
    /// A character that belongs to the call.
    private mutating func inside(_ c: Character) {
        if key == nil {
            guard let k = word(after: "<parameter=", c) else { return }
            key = k; schema = tools.first { $0.name == name }?.parameters?["properties"]?[k]; value = ""; breaks = 0; isNew = true; isOut = false; json += (members.isEmpty ? "{" : ",") + JSON.string(k).compact + ":"
        } else if c == "=", end.held.hasSuffix("\n<parameter") || (end.held == "<parameter" && breaks > 0) {             // a new line with the next parameter ends this one
            if end.held == "<parameter" { breaks -= 1 }; finish(); mark = "<parameter="
        } else { for x in end.add(c) { text(x) } }
    }
    /// A character that belongs to the value. Line breaks wait, as the last one does not.
    private mutating func text(_ c: Character) { if c == "\n" { breaks += 1 } else { write(String(c)) } }
    /// Adds the line breaks that waited to the value, and `s`. The line break after `<parameter=KEY>` is left out, and `n` more.
    private mutating func write(_ s: String, without n: Int = 0) {
        let t = String(repeating: "\n", count: max(0, breaks - n - (isNew ? 1 : 0))) + s; value += t; if isOut { JSON.escape(t, &json) }; breaks = 0; isNew = false
    }
    private mutating func finish() {
        write("", without: 1); let x = OutputParser.value(value, schema) { v in CallGuide.repaired(v, of: key!, in: tools.first { $0.name == name }) }; json += isOut ? "\"" : x.compact
        members.removeAll { $0.key == key }; members.append(.init(key!, x)); key = nil; end.held = ""
    }

    /// Finds the end of a text that can itself contain the mark that ends it: the last one counts. So what follows one waits for the next.
    private struct Ending {
        let mark: String, other: String; var held = ""
        /// `other`: a mark that has to be seen before its first characters are given out.
        init(_ mark: String, or other: String = "") { self.mark = mark; self.other = other }
        /// What stands before the end for sure, now that `c` has come, too.
        mutating func add(_ c: Character) -> String {
            if held.isEmpty, c != "<" { return String(c) }
            held.append(c)
            if held.hasPrefix(mark) {
                guard c == ">", held.utf8.count > mark.utf8.count, held.hasSuffix(mark) else { return "" }
                defer { held = mark }; return String(held.dropLast(mark.count))
            }
            if mark.hasPrefix(held) || other.hasPrefix(held) { return "" }
            defer { held = c == "<" ? "<" : "" }; return c == "<" ? String(held.dropLast()) : held                         // no mark has a second "<"
        }
        /// What belongs to the text if nothing follows.
        var rest: String { held.hasPrefix(mark) ? "" : held }
    }
}
