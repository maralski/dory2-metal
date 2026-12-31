// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

/// OpenAI's Responses. Tools that OpenAI runs itself, such as web search, do not exist here; the model is not told about them.
extension API {
    func responses(_ x: JSON, _ out: Reply) async throws {
        let f = Fields(x); var talk: [Message] = []
        if let id = try f.string("previous_response_id") { guard let old = await kept.get(id) else { throw APIError(.notFound, "there is no response \(id) here; the last \(KeptResponses.most) are kept") }; talk = old.conversation }
        guard let input = x.given("input") else { throw APIError(.badRequest, "'input' is missing") }
        if let s = input.string { talk.append(Message(.user, s)) } else if let a = input.array { try API.add(a, to: &talk) } else { throw APIError(.badRequest, "'input' must be a text or a list") }
        let own = talk; if let s = try f.string("instructions"), !s.isEmpty { if talk.first?.role == .system { talk[0].text = s + "\n\n" + talk[0].text } else { talk.insert(Message(.system, s), at: 0) } }
        guard !talk.isEmpty else { throw APIError(.badRequest, "'input' is empty") }
        var r = Assistant.Request(talk); try common(&r, x); r.stop = []; r.limit = try f.int("max_output_tokens", 1...Int.max)
        r.tools = try (f.array("tools") ?? []).filter { $0["type"]?.string == "function" }.map { try API.function($0) }; try API.choice(&r, x.given("tool_choice"))
        try API.effort(&r, x.given("reasoning")?.given("effort")?.string); leaveOutReasoning(&r, x); keepShort(&r, x)
        if let form = x.given("text")?.given("format") {
            switch form["type"]?.string { case "text": break; case "json_object": r.format = .json
            case "json_schema": guard let s = form["schema"] else { throw APIError(.badRequest, "'text.format' lacks a schema") }; r.format = .schema(s)
            default: throw APIError(.badRequest, "'text.format' must have the type text, json_object or json_schema") }
        }
        let id = API.id("resp_"), now = Date().timeIntervalSince1970, model = x["model"]?.string ?? API.model, store = try f.bool("store") ?? true
        func response(_ status: String, _ items: [JSON], _ a: Answer?, limit: Bool = false) -> JSON {
            ["id": .string(id), "object": "response", "created_at": JSON(Int(now)), "status": .string(status), "error": nil, "incomplete_details": limit ? ["reason": "max_output_tokens"] : nil, "instructions": x["instructions"] ?? nil, "max_output_tokens": x["max_output_tokens"] ?? nil,
             "model": .string(model), "output": .array(items), "parallel_tool_calls": x["parallel_tool_calls"] ?? true, "previous_response_id": x["previous_response_id"] ?? nil, "reasoning": x["reasoning"] ?? ["effort": nil, "summary": nil], "store": .bool(store), "temperature": JSON(r.sampling.temperature),
             "text": x["text"] ?? ["format": ["type": "text"]], "tool_choice": x["tool_choice"] ?? "auto", "tools": x["tools"] ?? [], "top_p": JSON(r.sampling.topP), "truncation": "disabled", "metadata": x["metadata"] ?? [:],
             "usage": a.map { a in ["input_tokens": JSON(a.promptTokens), "input_tokens_details": ["cached_tokens": JSON(a.reused)], "output_tokens": JSON(a.tokens.count), "output_tokens_details": ["reasoning_tokens": JSON(a.reasoningTokens(r))], "total_tokens": JSON(a.promptTokens + a.tokens.count)] } ?? nil]
        }
        // A program that asks for summaries looks for the reasoning there, and nowhere else. There is only one kind of reasoning here, so it gets that.
        let summary = x.given("reasoning")?.given("summary") != nil || x.given("reasoning")?.given("generate_summary") != nil, sealed = try f.strings("include")?.contains("reasoning.encrypted_content") ?? false
        func thought(_ s: String) -> JSON { ["type": summary ? "summary_text" : "reasoning_text", "text": .string(s)] }
        func reasoning(_ id: String, _ s: String, _ status: String = "completed") -> JSON {
            let parts: JSON = s.isEmpty ? [] : [thought(s)]
            return .object(leavingOutNil: ["id": .string(id), "type": "reasoning", "summary": summary ? parts : [], "content": summary ? nil : parts, "encrypted_content": sealed && !s.isEmpty ? .string(API.seal + Data(s.utf8).base64EncodedString()) : nil, "status": .string(status)])
        }
        func part(_ s: String) -> JSON { ["type": "output_text", "text": .string(s), "annotations": [], "logprobs": []] }
        func message(_ id: String, _ s: String?, _ status: String) -> JSON { ["id": .string(id), "type": "message", "status": .string(status), "role": "assistant", "content": s.map { [part($0)] } ?? []] }
        func call(_ item: String, _ id: String, _ name: String, _ arguments: String, _ status: String = "completed") -> JSON { ["id": .string(item), "type": "function_call", "status": .string(status), "call_id": .string(id), "name": .string(name), "arguments": .string(arguments)] }
        /// Later requests can refer to the answer. A call that was cut off is not kept for them: it was never made.
        func finish(_ w: Whole, _ items: [JSON]) async -> JSON {
            let cut = w.finish == .limit, v = response(cut ? "incomplete" : "completed", items, w.answer, limit: cut)
            if store { await kept.keep(id, own + [Message(.assistant, w.text, reasoning: w.reasoning.isEmpty ? nil : w.reasoning, calls: w.calls)], v) }; return v
        }

        guard try f.bool("stream") == true else {
            let w = try await whole(r, out); var items: [JSON] = [], calls = w.calls.map { call(API.id("fc_"), $0.id, $0.name, $0.arguments.compact) }; if let c = w.unfinished { calls.append(call(API.id("fc_"), c.id, c.name, c.arguments, "incomplete")) }
            if !w.reasoning.isEmpty { items.append(reasoning(API.id("rs_"), w.reasoning)) }; if !w.text.isEmpty || calls.isEmpty { items.append(message(API.id("msg_"), w.text, w.finish == .limit && calls.isEmpty ? "incomplete" : "completed")) }
            return try await out.send(await finish(w, items + calls))
        }
        out.stream(API.events, idle: API.idle); let pieces = try await start(r); try await out.begin(); var number = 0, items: [JSON] = [], w = Whole(), open: (kind: String, id: String, text: String)?, calling = ""
        func event(_ type: String, _ m: JSON.Member...) async throws { let v = JSON.object([.init("type", .string(type)), .init("sequence_number", JSON(number))] + m); number += 1; try await out.write("event: \(type)\ndata: \(v.compact)\n\n") }
        func close(_ status: String = "completed") async throws {
            guard let o = open else { return }; open = nil; let thinks = o.kind == "reasoning", at = JSON.Member("output_index", JSON(items.count)), item = JSON.Member("item_id", .string(o.id)), zero = JSON.Member(thinks && summary ? "summary_index" : "content_index", 0), done: JSON
            if thinks { done = reasoning(o.id, o.text, status); try await event(summary ? "response.reasoning_summary_text.done" : "response.reasoning_text.done", item, at, zero, .init("text", .string(o.text))); try await event(summary ? "response.reasoning_summary_part.done" : "response.content_part.done", item, at, zero, .init("part", thought(o.text))) }
            else { done = message(o.id, o.text, status); try await event("response.output_text.done", item, at, zero, .init("text", .string(o.text)), .init("logprobs", [])); try await event("response.content_part.done", item, at, zero, .init("part", part(o.text))) }
            try await event("response.output_item.done", at, .init("item", done)); items.append(done)
        }
        func close(call id: String, _ name: String, _ arguments: String, _ status: String = "completed") async throws {
            let at = JSON.Member("output_index", JSON(items.count)), done = call(calling, id, name, arguments, status)
            try await event("response.function_call_arguments.done", .init("item_id", .string(calling)), at, .init("name", .string(name)), .init("arguments", .string(arguments))); try await event("response.output_item.done", at, .init("item", done)); items.append(done)
        }
        func write(_ kind: String, _ s: String) async throws {
            let thinks = kind == "reasoning", zero = JSON.Member(thinks && summary ? "summary_index" : "content_index", 0)
            if open?.kind != kind {
                try await close(); let new = API.id(thinks ? "rs_" : "msg_"), at = JSON.Member("output_index", JSON(items.count)); open = (kind, new, "")
                try await event("response.output_item.added", at, .init("item", thinks ? reasoning(new, "", "in_progress") : message(new, nil, "in_progress")))
                try await event(thinks && summary ? "response.reasoning_summary_part.added" : "response.content_part.added", .init("item_id", .string(new)), at, zero, .init("part", thinks ? thought("") : part("")))
            }
            open!.text += s; let to: [JSON.Member] = [.init("item_id", .string(open!.id)), .init("output_index", JSON(items.count)), zero, .init("delta", .string(s))]
            let type = !thinks ? "response.output_text.delta" : summary ? "response.reasoning_summary_text.delta" : "response.reasoning_text.delta", v = JSON.object([.init("type", .string(type)), .init("sequence_number", JSON(number))] + to + (thinks ? [] : [.init("logprobs", [])])); number += 1; try await out.write("event: \(type)\ndata: \(v.compact)\n\n")
        }
        try await event("response.created", .init("response", response("in_progress", [], nil))); try await event("response.in_progress", .init("response", response("in_progress", [], nil)))
        for try await p in pieces {
            w.add(p)
            switch p {
            case .reasoning(let s): try await write("reasoning", s)
            case .text(let s): try await write("text", s)
            case .calling(let id, let name): try await close(); calling = API.id("fc_"); try await event("response.output_item.added", .init("output_index", JSON(items.count)), .init("item", call(calling, id, name, "", "in_progress")))
            case .arguments(let s): try await event("response.function_call_arguments.delta", .init("item_id", .string(calling)), .init("output_index", JSON(items.count)), .init("delta", .string(s)))
            case .call(let c): try await close(call: c.id, c.name, c.arguments.compact)
            case .done(let e, _):
                if w.text.isEmpty && w.calls.isEmpty && e != .limit { try await write("text", "") }; try await close(e == .limit ? "incomplete" : "completed")
                if let c = w.unfinished { try await close(call: c.id, c.name, c.arguments, "incomplete") }       // OpenAI ends the item, too, with its JSON text unfinished
                let v = await finish(w, items); try await event(e == .limit ? "response.incomplete" : "response.completed", .init("response", v))
            }
        }
        try await out.end()
    }

    /// Programs that keep no answers here get the reasoning in this field, which they send back as it is. It is no secret, so it is only packed, not encrypted.
    private static let seal = "dory-1:"
    /// Adds the items of a request to a conversation. What belongs to one answer (reasoning, text, calls) comes as separate items.
    private static func add(_ items: [JSON], to talk: inout [Message]) throws {
        var thought: String?
        func answer() -> Int { if talk.last?.role != .assistant || thought != nil { talk.append(Message(.assistant, "", reasoning: thought)); thought = nil }; return talk.count - 1 }
        for i in items {
            switch i["type"]?.string ?? "message" {
            case "message":
                let s = try text(i["content"])
                switch i["role"]?.string { case "user": talk.append(Message(.user, s)); case "system", "developer": talk.append(Message(.system, s)); case "assistant": let a = answer(); talk[a].text += s
                default: throw APIError(.badRequest, "a message has the unknown role '\(i["role"]?.string ?? "")'") }
            case "reasoning":
                if let s = i.given("encrypted_content")?.string, s.hasPrefix(seal), let d = Data(base64Encoded: String(s.dropFirst(seal.count))) { thought = String(decoding: d, as: UTF8.self) }
                else { let s = try text(i.given("content")?.array?.isEmpty == false ? i["content"] : i["summary"]); thought = s.isEmpty ? nil : s }
            case "function_call": guard let n = i["name"]?.string else { throw APIError(.badRequest, "a function call needs a name") }; let a = answer(); talk[a].calls.append(ToolCall(id: i["call_id"]?.string ?? ToolCall.newID(), name: n, arguments: try arguments(i["arguments"])))
            case "function_call_output": talk.append(Message(.tool, try text(i["output"])))
            case "item_reference": throw APIError(.badRequest, "references to items are not supported; send the items or 'previous_response_id'")
            default: break                                            // traces of tools that only exist at OpenAI
            }
        }
        // several system messages: the template knows one, at the start
        let system = talk.filter { $0.role == .system }; if system.count > 1 || (system.count == 1 && talk[0].role != .system) { talk.removeAll { $0.role == .system }; talk.insert(Message(.system, system.map(\.text).joined(separator: "\n\n")), at: 0) }
    }
}
