// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

/// Ollama's own API, for programs that look for Ollama on this Mac.
extension API {
    /// Programs ask for the version to find out what they may use. These forms are those of this one.
    static let ollamaVersion = "0.13.0"

    private func settings(_ r: inout Assistant.Request, _ x: JSON) throws {
        let o = Fields(x.given("options") ?? [:]), f = Fields(x); r.loops = try o.int("loops", 1...4) ?? (try loops(try f.string("model")))
        var s = Sampling(); s.temperature = try o.double("temperature", 0...10) ?? settings.temperature; s.topP = try o.double("top_p", 0...1) ?? settings.topP; s.topK = max(0, try o.int("top_k", -1...Int.max) ?? 0); s.minP = try o.double("min_p", 0...1) ?? 0
        s.presencePenalty = try o.double("presence_penalty", -2...2) ?? 0; s.frequencyPenalty = try o.double("frequency_penalty", -2...2) ?? 0; s.repeatPenalty = try o.double("repeat_penalty", 0.01...10) ?? 1; s.seed = try API.seed(o); r.sampling = s
        r.stop = try o.strings("stop") ?? []; r.mostReasoning = settings.mostReasoning; r.limit = try o.int("num_predict", Int.min...Int.max).flatMap { $0 > 0 ? $0 : nil }
        if let t = x.given("think") { if let b = t.bool { r.think = b } else { try API.effort(&r, t.string ?? "?") } }; leaveOutReasoning(&r, x); keepShort(&r, x)
        if let form = x.given("format"), form != "" { if form == "json" { r.format = .json } else if form.object != nil { r.format = .schema(form) } else { throw APIError(.badRequest, "'format' must be json or a schema") } }
    }
    private func send(_ r: Assistant.Request, _ x: JSON, _ out: Reply, _ piece: @escaping (_ text: String, _ thinking: String?, _ calls: [ToolCall]) -> [JSON.Member]) async throws {
        let name = x["model"]?.string ?? API.model, start = Date(), stream = try Fields(x).bool("stream") ?? true
        func line(_ m: [JSON.Member], _ done: Bool, _ more: [JSON.Member] = []) -> JSON { .object([.init("model", .string(name)), .init("created_at", .string(ISO8601DateFormatter().string(from: Date())))] + m + [.init("done", .bool(done))] + more) }
        func end(_ f: Assistant.Finish, _ a: Answer) -> [JSON.Member] {
            func ns(_ s: Double) -> JSON { JSON(Int(s * 1e9)) }
            return [.init("done_reason", f == .limit ? "length" : "stop"), .init("total_duration", ns(Date().timeIntervalSince(start))), .init("load_duration", 0), .init("prompt_eval_count", JSON(a.promptTokens)), .init("prompt_eval_duration", ns(a.promptSeconds)), .init("eval_count", JSON(a.tokens.count)), .init("eval_duration", ns(a.seconds))]
        }
        guard stream else { let w = try await whole(r, out); return try await out.send(line(piece(w.text, w.reasoning.isEmpty ? nil : w.reasoning, w.calls), true, end(w.finish, w.answer))) }
        out.stream("application/x-ndjson", idle: line(piece("", nil, []), false).compact + "\n"); let pieces = try await self.start(r); try await out.begin()
        for try await p in pieces {
            let v: JSON
            switch p { case .reasoning(let s): v = line(piece("", s, []), false); case .text(let s): v = line(piece(s, nil, []), false); case .call(let c): v = line(piece("", nil, [c]), false); case .done(let f, let a): v = line(piece("", nil, []), true, end(f, a))
            case .calling, .arguments: continue }                        // Ollama sends a call as a whole. So one that was cut off is not there: with an object for arguments, it would look whole.
            try await out.write(v.compact + "\n")
        }
        try await out.end()
    }
    func ollamaChat(_ x: JSON, _ out: Reply) async throws {
        guard let list = try Fields(x).array("messages") else { throw APIError(.badRequest, "'messages' is missing") }
        guard !list.isEmpty else { _ = try loops(x["model"]?.string); return try await out.send(["model": x["model"] ?? nil, "message": ["role": "assistant", "content": ""], "done": true, "done_reason": "load"]) }       // Ollama loads the model then
        var r = Assistant.Request(try list.map { m in
            if m.given("images")?.array?.isEmpty == false { throw APIError(.badRequest, "Dory2.0 reads only text, no images") }
            var n = try API.message(m); if let t = m.given("thinking")?.string { n.reasoning = t }; return n
        })
        try settings(&r, x); r.tools = try (Fields(x).array("tools") ?? []).map { t in guard let d = t["function"], d.object != nil else { throw APIError(.badRequest, "a tool needs a function") }; return try API.function(d) }
        try await send(r, x, out) { s, thinking, calls in
            [.init("message", .object(leavingOutNil: ["role": "assistant", "content": .string(s), "thinking": thinking.map { .string($0) }, "tool_calls": calls.isEmpty ? nil : .array(calls.map { ["id": .string($0.id), "function": ["name": .string($0.name), "arguments": $0.arguments]] })]))]
        }
    }
    func ollamaGenerate(_ x: JSON, _ out: Reply) async throws {
        let f = Fields(x), prompt = try f.string("prompt") ?? ""; if x.given("images")?.array?.isEmpty == false { throw APIError(.badRequest, "Dory2.0 reads only text, no images") }
        if try f.string("suffix")?.isEmpty == false { throw APIError(.badRequest, "'suffix' is not supported; Dory2.0 was not trained to fill gaps") }
        guard !prompt.isEmpty else { _ = try loops(x["model"]?.string); return try await out.send(["model": x["model"] ?? nil, "response": "", "done": true, "done_reason": "load"]) }
        var r = try f.bool("raw") == true ? Assistant.Request(continuing: prompt) : Assistant.Request((try f.string("system")).map { [Message(.system, $0), Message(.user, prompt)] } ?? [Message(.user, prompt)]); try settings(&r, x)
        try await send(r, x, out) { s, thinking, _ in JSON.object(leavingOutNil: ["response": .string(s), "thinking": thinking.map { .string($0) }]).object! }
    }

    private static let details: JSON = ["parent_model": "", "format": "safetensors", "family": "dory2", "families": ["dory2"], "parameter_size": "4.1B", "quantization_level": "Q8_0"]
    private func entry(_ name: String) -> [JSON.Member] {
        let n = name.contains(":") ? name : name + ":latest"
        return [.init("name", .string(n)), .init("model", .string(n)), .init("size", 4_040_410_880), .init("digest", .string(String(Library.revision))), .init("details", API.details)]
    }
    private var day: String { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(started))) }
    var ollamaTags: JSON { ["models": .array(names.map { .object(entry($0) + [.init("modified_at", .string(day))]) })] }
    var ollamaRunning: JSON { ["models": [.object(entry(API.model) + [.init("size_vram", 4_040_410_880), .init("context_length", JSON(backend.context)), .init("expires_at", "2100-01-01T00:00:00Z")])]] }
    func ollamaShow(_ x: JSON) throws -> JSON {
        _ = try loops(x["model"]?.string ?? x["name"]?.string)
        return ["license": "OpenMDW-1.1", "modelfile": "", "parameters": .string(String(format: "temperature %g\ntop_p %g", settings.temperature, settings.topP)), "template": "{{ .Prompt }}", "details": API.details, "modified_at": .string(day), "capabilities": ["completion", "tools", "thinking"],
                "model_info": ["general.architecture": "dory2", "general.parameter_count": 4_116_202_816, "dory2.context_length": JSON(backend.context), "dory2.embedding_length": 3072, "dory2.block_count": 52]]
    }
}
