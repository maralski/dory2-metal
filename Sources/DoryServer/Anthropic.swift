// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

/// Anthropic's Messages. The model thinks first if the request turns `thinking` on.
extension API {
    private func request(_ x: JSON) throws -> Assistant.Request {
        let f = Fields(x); guard let list = try f.array("messages"), !list.isEmpty else { throw APIError(.badRequest, "'messages' is missing or empty") }
        var talk: [Message] = []; if let s = x.given("system") { talk.append(Message(.system, try API.blocks(s))) }
        for m in list {
            let role = m["role"]?.string; guard let c = m["content"] else { throw APIError(.badRequest, "a message lacks its 'content'") }
            if let s = c.string { talk.append(Message(role == "assistant" ? .assistant : role == "system" ? .system : .user, s)); continue }
            guard let parts = c.array else { throw APIError(.badRequest, "'content' must be a text or a list of blocks") }
            switch role {
            case "assistant":
                var a = Message(.assistant, "")
                for p in parts {
                    switch p["type"]?.string {
                    case "text": a.text += p["text"]?.string ?? ""
                    case "thinking": a.reasoning = (a.reasoning ?? "") + (p["thinking"]?.string ?? "")
                    case "redacted_thinking": break
                    case "tool_use": guard let n = p["name"]?.string else { throw APIError(.badRequest, "a tool_use block needs a name") }; a.calls.append(ToolCall(id: p["id"]?.string ?? ToolCall.newID(), name: n, arguments: try API.arguments(p["input"])))
                    case let t: throw APIError(.badRequest, "Dory2.0 reads only text, not '\(t ?? "")'")
                    }
                }
                talk.append(a)
            case "user", "system":
                var said = ""
                for p in parts {
                    if p["type"]?.string == "tool_result" { let s = try API.blocks(p["content"]); talk.append(Message(.tool, p["is_error"]?.bool == true ? "Error: " + s : s)) } else { said += try API.blocks([p]) }
                }
                if !said.isEmpty || !parts.contains(where: { $0["type"]?.string == "tool_result" }) { talk.append(Message(role == "system" ? .system : .user, said)) }
            default: throw APIError(.badRequest, "a message has the unknown role '\(role ?? "")'")
            }
        }
        var r = Assistant.Request(talk); try common(&r, x); r.stop = try f.strings("stop_sequences") ?? []
        r.tools = try (f.array("tools") ?? []).filter { $0["input_schema"] != nil }.map { try API.function($0, parameters: "input_schema") }; try API.choice(&r, x.given("tool_choice"))
        let kind = x.given("thinking")?["type"]?.string; r.think = kind != nil && kind != "disabled"
        if let e = x.given("output_config")?.given("effort")?.string { r.briefly = e == "low" }; keepShort(&r, x)
        if let form = (x.given("output_config")?.given("format") ?? x.given("output_format")), form["type"]?.string == "json_schema" { guard let s = form["schema"] else { throw APIError(.badRequest, "the output format lacks a schema") }; r.format = .schema(s) }
        return r
    }
    /// The text of blocks. Documents count if they are plain text.
    private static func blocks(_ v: JSON?) throws -> String {
        guard let v, v != .null else { return "" }; if let s = v.string { return s }
        guard let parts = v.array else { throw APIError(.badRequest, "'content' must be a text or a list of blocks") }
        return try parts.map { p in
            switch p["type"]?.string {
            case "text": return p["text"]?.string ?? ""
            case "document" where p["source"]?["type"]?.string == "text": return p["source"]?["data"]?.string ?? ""
            case "tool_reference": return p["tool_name"]?.string ?? ""
            case let t: throw APIError(.badRequest, "Dory2.0 reads only text, not '\(t ?? "")'")
            }
        }.joined(separator: "\n")
    }

    func countTokens(_ x: JSON, _ out: Reply) async throws { try await out.send(["input_tokens": JSON(backend.tokens(of: try request(x)).count)]) }

    func messages(_ x: JSON, _ out: Reply) async throws {
        let f = Fields(x); guard let most = try f.int("max_tokens", 1...Int.max) else { throw APIError(.badRequest, "'max_tokens' is missing") }; let r = try { var r = try request(x); r.limit = most; return r }()
        let id = API.id("msg_"), name = x["model"]?.string ?? API.model
        func why(_ f: Assistant.Finish) -> (reason: JSON, stop: JSON) { switch f { case .end: ("end_turn", nil); case .limit: ("max_tokens", nil); case .calls: ("tool_use", nil); case .stop(let s): ("stop_sequence", .string(s)) } }
        func usage(_ a: Answer) -> JSON { ["input_tokens": JSON(a.promptTokens - a.reused), "cache_creation_input_tokens": 0, "cache_read_input_tokens": JSON(a.reused), "output_tokens": JSON(a.tokens.count), "output_tokens_details": ["thinking_tokens": JSON(a.reasoningTokens(r))]] }
        func use(_ id: String, _ name: String, _ input: JSON) -> JSON { ["type": "tool_use", "id": .string("toolu_" + id.replacingOccurrences(of: "call_", with: "")), "name": .string(name), "input": input] }

        guard try f.bool("stream") == true else {
            let w = try await whole(r, out); var content: [JSON] = []; if !w.reasoning.isEmpty { content.append(["type": "thinking", "thinking": .string(w.reasoning), "signature": ""]) }
            if !w.text.isEmpty { content.append(["type": "text", "text": .string(w.text)]) }; content += w.calls.map { use($0.id, $0.name, $0.arguments) }; let e = why(w.finish)
            if let c = w.unfinished { content.append(use(c.id, c.name, [:])) }           // `input` is an object and would look whole with what there is of it. Anthropic leaves it empty, too.
            return try await out.send(["id": .string(id), "type": "message", "role": "assistant", "model": .string(name), "content": .array(content), "stop_reason": e.reason, "stop_sequence": e.stop, "usage": usage(w.answer)])
        }
        let known = backend.tokens(of: r).count; out.stream(API.events, idle: API.idle); let pieces = try await start(r); try await out.begin(); var at = 0, open: String?
        func event(_ v: JSON) async throws { try await out.write("event: \(v["type"]!.string!)\ndata: \(v.compact)\n\n") }
        func delta(_ d: JSON) async throws { try await event(["type": "content_block_delta", "index": JSON(at), "delta": d]) }
        func close() async throws { guard let o = open else { return }; if o == "thinking" { try await delta(["type": "signature_delta", "signature": ""]) }; try await event(["type": "content_block_stop", "index": JSON(at)]); at += 1; open = nil }
        func begin(_ kind: String, _ block: JSON) async throws { if open == kind, kind != "tool_use" { return }; try await close(); open = kind; try await event(["type": "content_block_start", "index": JSON(at), "content_block": block]) }
        try await event(["type": "message_start", "message": ["id": .string(id), "type": "message", "role": "assistant", "model": .string(name), "content": [], "stop_reason": nil, "stop_sequence": nil, "usage": ["input_tokens": JSON(known), "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 0]]])
        for try await p in pieces {
            switch p {
            case .reasoning(let s): try await begin("thinking", ["type": "thinking", "thinking": "", "signature": ""]); try await delta(["type": "thinking_delta", "thinking": .string(s)])
            case .text(let s): try await begin("text", ["type": "text", "text": ""]); try await delta(["type": "text_delta", "text": .string(s)])
            case .calling(let id, let name): try await begin("tool_use", use(id, name, [:]))
            case .arguments(let s): try await delta(["type": "input_json_delta", "partial_json": .string(s)])
            case .call: try await close()
            case .done(let f, let a):
                if open != "tool_use" { try await close() }; let e = why(f)              // the block of a call that was cut off does not end; Anthropic does the same, and Claude Code then goes on by itself
                try await event(["type": "message_delta", "delta": ["stop_reason": e.reason, "stop_sequence": e.stop], "usage": usage(a)]); try await event(["type": "message_stop"])
            }
        }
        try await out.end()
    }
}
