// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

/// OpenAI's Chat Completions and Completions.
extension API {
    func chat(_ x: JSON, _ out: Reply) async throws {
        let f = Fields(x); guard let list = try f.array("messages"), !list.isEmpty else { throw APIError(.badRequest, "'messages' is missing or empty") }
        var r = Assistant.Request(try list.map(API.message)); try common(&r, x); r.limit = try f.int("max_completion_tokens", 1...Int.max) ?? f.int("max_tokens", 1...Int.max)
        r.tools = try (f.array("tools") ?? []).filter { $0["type"]?.string ?? "function" == "function" }.map { t in guard let d = t["function"], d.object != nil else { throw APIError(.badRequest, "a tool needs a function") }; return try API.function(d) }
        try API.choice(&r, x.given("tool_choice")); try API.effort(&r, try f.string("reasoning_effort"))
        if let k = x.given("reasoning") { let f = Fields(k); try API.effort(&r, try f.string("effort")); r.think = try f.bool("enabled") ?? r.think }           // OpenRouter's way
        if let t = x.given("thinking")?["type"]?.string { r.think = t != "disabled" }; r.think = try f.bool("enable_thinking") ?? r.think                       // DeepSeek's and Qwen's
        if let k = x.given("chat_template_kwargs") { let f = Fields(k); r.think = try f.bool("enable_thinking") ?? r.think; r.briefly = try f.bool("medium_effort") ?? r.briefly }
        leaveOutReasoning(&r, x); keepShort(&r, x)
        if let form = x.given("response_format") {
            switch form["type"]?.string {
            case "text": break
            case "json_object": r.format = .json
            case "json_schema": guard let s = form["json_schema"]?["schema"] else { throw APIError(.badRequest, "'response_format' lacks a schema") }; r.format = .schema(s)
            default: throw APIError(.badRequest, "'response_format' must have the type text, json_object or json_schema")
            }
        }
        guard try f.int("n", 1...Int.max) ?? 1 == 1 else { throw APIError(.badRequest, "'n' must be 1; this server writes one answer per request") }
        if try f.bool("logprobs") == true { throw APIError(.badRequest, "'logprobs' is not supported") }
        let id = API.id("chatcmpl-"), name = x["model"]?.string ?? API.model, now = Int(Date().timeIntervalSince1970)

        guard try f.bool("stream") == true else {
            let w = try await whole(r, out); var calls = w.calls.map { API.call($0.id, $0.name, $0.arguments.compact) }; if let c = w.unfinished { calls.append(API.call(c.id, c.name, c.arguments)) }
            var m: [JSON.Member] = [.init("role", "assistant"), .init("content", w.text.isEmpty && !calls.isEmpty ? nil : .string(w.text))]
            if !w.reasoning.isEmpty { m.append(.init("reasoning_content", .string(w.reasoning))) }; if !calls.isEmpty { m.append(.init("tool_calls", .array(calls))) }
            return try await out.send(["id": .string(id), "object": "chat.completion", "created": JSON(now), "model": .string(name), "choices": [["index": 0, "message": .object(m), "logprobs": nil, "finish_reason": .string(API.reason(w.finish))]], "usage": API.usage(w.answer, r)])
        }
        let withUsage = x.given("stream_options")?["include_usage"]?.bool ?? false
        func chunk(_ delta: JSON, _ finish: JSON = nil) -> String {
            let v: JSON = ["id": .string(id), "object": "chat.completion.chunk", "created": JSON(now), "model": .string(name), "choices": [["index": 0, "delta": delta, "logprobs": nil, "finish_reason": finish]]]; return "data: \(v.compact)\n\n"
        }
        out.stream(API.events, idle: API.idle); let pieces = try await start(r); try await out.begin(); try await out.write(chunk(["role": "assistant", "content": ""])); var calls = 0
        for try await p in pieces {
            switch p {
            case .reasoning(let s): try await out.write(chunk(["reasoning_content": .string(s)]))
            case .text(let s): try await out.write(chunk(["content": .string(s)]))
            case .calling(let id, let name): try await out.write(chunk(["tool_calls": [API.call(id, name, "", index: calls)]]))
            case .arguments(let s): try await out.write(chunk(["tool_calls": [["index": JSON(calls), "function": ["arguments": .string(s)]]]]))
            case .call: calls += 1                                       // all of it has been sent
            case .done(let finish, let a):
                try await out.write(chunk([:], .string(API.reason(finish))))
                if withUsage { let v: JSON = ["id": .string(id), "object": "chat.completion.chunk", "created": JSON(now), "model": .string(name), "choices": [], "usage": API.usage(a, r)]; try await out.write("data: \(v.compact)\n\n") }
            }
        }
        try await out.write("data: [DONE]\n\n"); try await out.end()
    }

    static func message(_ m: JSON) throws -> Message {
        switch m["role"]?.string {
        case "system", "developer": return Message(.system, try text(m["content"]))
        case "user": return Message(.user, try text(m["content"]))
        case "tool", "function": return Message(.tool, try text(m["content"]))
        case "assistant":
            let calls = try (m.given("tool_calls")?.array ?? []).map { c -> ToolCall in
                guard let f = c["function"], let n = f["name"]?.string else { throw APIError(.badRequest, "a tool call needs a function with a name") }
                return ToolCall(id: c["id"]?.string ?? ToolCall.newID(), name: n, arguments: try arguments(f["arguments"]))
            }
            return Message(.assistant, try text(m["content"]), reasoning: (m.given("reasoning_content") ?? m.given("reasoning"))?.string, calls: calls)
        case let other: throw APIError(.badRequest, "a message has the unknown role '\(other ?? "")'")
        }
    }
    /// Arguments come as a text that holds JSON, or as an object. What a model got wrong earlier must not stop the conversation.
    static func arguments(_ v: JSON?) throws -> JSON {
        guard let v, v != .null else { return [:] }; if v.object != nil { return v }
        guard let s = v.string else { throw APIError(.badRequest, "the arguments of a tool call must be a text or an object") }
        if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }; if let o = try? JSON(parsing: s), o.object != nil { return o }; return ["arguments": .string(s)]
    }
    static func choice(_ r: inout Assistant.Request, _ c: JSON?) throws {
        guard let c else { return }
        switch c.string ?? c["type"]?.string {
        case "auto": break
        case "none": r.tools = []
        case "required", "any": guard !r.tools.isEmpty else { throw APIError(.badRequest, "a tool is required, but there are none") }; r.call = r.tools.count == 1 ? .function(r.tools[0].name) : .some
        case "function", "tool":
            let n = c["function"]?["name"]?.string ?? c["name"]?.string ?? ""; guard r.tools.contains(where: { $0.name == n }) else { throw APIError(.badRequest, "there is no tool '\(n)'") }; r.call = .function(n)
        default: throw APIError(.badRequest, "'tool_choice' must be auto, none, required or a function")
        }
    }
    static func call(_ id: String, _ name: String, _ arguments: String, index: Int? = nil) -> JSON { .object(leavingOutNil: ["index": index.map { JSON($0) }, "id": .string(id), "type": "function", "function": ["name": .string(name), "arguments": .string(arguments)]]) }
    static func reason(_ f: Assistant.Finish) -> String { switch f { case .end, .stop: "stop"; case .limit: "length"; case .calls: "tool_calls" } }
    static func usage(_ a: Answer, _ r: Assistant.Request) -> JSON {
        ["prompt_tokens": JSON(a.promptTokens), "completion_tokens": JSON(a.tokens.count), "total_tokens": JSON(a.promptTokens + a.tokens.count), "prompt_tokens_details": ["cached_tokens": JSON(a.reused)], "completion_tokens_details": ["reasoning_tokens": JSON(a.reasoningTokens(r))]]
    }

    // MARK: - Completions

    func complete(_ x: JSON, _ out: Reply) async throws {
        let f = Fields(x); guard let p = x.given("prompt") else { throw APIError(.badRequest, "'prompt' is missing") }
        let prompts: [String]
        if let s = p.string { prompts = [s] } else if let a = p.array, !a.isEmpty {
            func decoded(_ a: [JSON]) throws -> String { let ids = a.compactMap(\.int); guard ids.count == a.count, ids.allSatisfy({ (0..<Dory.words).contains($0) }) else { throw APIError(.badRequest, "'prompt' must hold texts or tokens") }; return backend.text(of: ids) }
            prompts = a[0].int != nil ? [try decoded(a)] : try a.map { v in if let s = v.string { return s }; guard let t = v.array else { throw APIError(.badRequest, "'prompt' must hold texts or tokens") }; return try decoded(t) }
        } else { throw APIError(.badRequest, "'prompt' must be a text or a list") }
        if x.given("suffix")?.string?.isEmpty == false { throw APIError(.badRequest, "'suffix' is not supported; Dory2.0 was not trained to fill gaps") }
        guard try f.int("n", 1...Int.max) ?? 1 == 1, try f.int("best_of", 1...Int.max) ?? 1 == 1 else { throw APIError(.badRequest, "'n' and 'best_of' must be 1") }
        if x.given("logprobs") != nil, x["logprobs"] != false { throw APIError(.badRequest, "'logprobs' is not supported") }
        let echo = try f.bool("echo") ?? false, stream = try f.bool("stream") ?? false, withUsage = x.given("stream_options")?["include_usage"]?.bool ?? false; guard !stream || prompts.count == 1 else { throw APIError(.badRequest, "only one prompt at a time can be streamed") }
        let id = API.id("cmpl-"), name = x["model"]?.string ?? API.model, now = Int(Date().timeIntervalSince1970)
        func answer(_ choices: [JSON], _ usage: JSON?) -> JSON { .object(leavingOutNil: ["id": .string(id), "object": "text_completion", "created": JSON(now), "model": .string(name), "choices": .array(choices), "usage": usage]) }
        func choice(_ i: Int, _ s: String, _ finish: JSON) -> JSON { ["index": JSON(i), "text": .string(s), "logprobs": nil, "finish_reason": finish] }
        func request(_ s: String) throws -> Assistant.Request { var r = Assistant.Request(continuing: s); try common(&r, x); r.limit = try f.int("max_tokens", 1...Int.max) ?? 16; return r }
        if stream {
            let r = try request(prompts[0]); out.stream(API.events, idle: API.idle); let pieces = try await start(r); try await out.begin(); if echo { try await out.write("data: \(answer([choice(0, prompts[0], nil)], nil).compact)\n\n") }
            for try await p in pieces {
                switch p {
                case .text(let s): try await out.write("data: \(answer([choice(0, s, nil)], nil).compact)\n\n")
                case .done(let e, let a): try await out.write("data: \(answer([choice(0, "", .string(API.reason(e)))], nil).compact)\n\n"); if withUsage { try await out.write("data: \(answer([], API.usage(a, r)).compact)\n\n") }
                default: break
                }
            }
            try await out.write("data: [DONE]\n\n"); return try await out.end()
        }
        var choices: [JSON] = [], sum = Answer(), last = try request(prompts[0])
        for (i, p) in prompts.enumerated() {
            last = try request(p); let w = try await whole(last, out); choices.append(choice(i, (echo ? p : "") + w.text, .string(API.reason(w.finish)))); sum.promptTokens += w.answer.promptTokens; sum.tokens += w.answer.tokens; sum.reused += w.answer.reused
        }
        try await out.send(answer(choices, API.usage(sum, last)))
    }
}
