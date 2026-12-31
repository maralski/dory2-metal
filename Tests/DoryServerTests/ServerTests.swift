// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
@testable import DoryKit
import Foundation
import Network
import Testing
@testable import DoryServer

/// Stands in for the model, so that these tests need no weights. It says what it was asked, and does what the last message tells it to.
final class Echo: Backend, @unchecked Sendable {
    private let lock = NSLock(); private var _last: Assistant.Request?, _stopped = false
    var last: Assistant.Request { lock.withLock { _last! } }
    var stopped: Bool { lock.withLock { _stopped } }
    let context = 1000
    func tokens(of r: Assistant.Request) -> [Int] { Array(repeating: 100, count: 7) }
    func text(of tokens: [Int]) -> String { tokens.map { "<\($0)>" }.joined() }
    func respond(to r: Assistant.Request) -> AsyncThrowingStream<Assistant.Output, Error> {
        lock.withLock { _last = r; _stopped = false }
        let q: String = switch r.input { case .conversation(let m): m.last!.text; case .text(let s): s }
        return AsyncThrowingStream { out in
            var a = Answer(); a.promptTokens = 7; a.reused = 3; a.tokens = [20, 21, 13, 22, 23]; a.seconds = 0.1; a.promptSeconds = 0.05
            if q == "too long" { return out.finish(throwing: DoryError.tooLong(tokens: 2000, limit: 1000)) }
            if q.hasPrefix("slow") { let t = Task { try? await Task.sleep(nanoseconds: 700_000_000); if q == "slow and too long" { return out.finish(throwing: DoryError.tooLong(tokens: 2000, limit: 1000)) }; out.yield(.text("At last")); try? await Task.sleep(nanoseconds: 700_000_000); out.yield(.done(.end, a)); out.finish() }; out.onTermination = { _ in t.cancel() }; return }
            if q.hasSuffix("forever") { let calls = q == "call forever", t = Task { if calls { out.yield(.calling(id: "call_1", name: "add")); out.yield(.arguments(#"{"a":""#)) }; while !Task.isCancelled { out.yield(calls ? .arguments("on and ") : .text("on and ")); try? await Task.sleep(nanoseconds: 5_000_000) }; self.lock.withLock { self._stopped = true }; out.finish() }; out.onTermination = { _ in t.cancel() }; return }
            if r.think, case .conversation = r.input { out.yield(.reasoning("Let me ")); out.yield(.reasoning("think.")) }
            if q == "call" {
                out.yield(.calling(id: "call_1", name: "add")); out.yield(.arguments(#"{"a":"#)); out.yield(.arguments(#"1,"b":"zw"#)); out.yield(.arguments(#"ei"}"#)); out.yield(.call(ToolCall(id: "call_1", name: "add", arguments: ["a": 1, "b": "zwei"])))
                out.yield(.calling(id: "call_2", name: "now")); out.yield(.arguments("{}")); out.yield(.call(ToolCall(id: "call_2", name: "now", arguments: [:]))); out.yield(.done(.calls, a)); return out.finish()
            }
            if q.contains("<tool_call>") {                                                 // calls as the model writes them, three characters at a time. At ✂ the limit strikes.
                let cut = q.hasSuffix("✂"), parts = (cut ? String(q.dropLast()) : q).components(separatedBy: "<tool_call>")
                for (i, raw) in parts.enumerated() {
                    if i == 0 { if !raw.isEmpty { out.yield(.text(raw)) }; continue }; var reader = CallReader(r.tools), rest = Array(raw.unicodeScalars)[...], pieces: [OutputParser.Piece] = []
                    while !rest.isEmpty { var s = ""; s.unicodeScalars.append(contentsOf: rest.prefix(3)); rest = rest.dropFirst(3); pieces += reader.add(s) }; pieces += cut && i == parts.count - 1 ? reader.cut() : reader.add("", last: true)
                    for p in pieces { switch p { case .reasoning(let s): out.yield(.reasoning(s)); case .text(let s): out.yield(.text(s)); case .calling(let id, let name): out.yield(.calling(id: id, name: name)); case .arguments(let s): out.yield(.arguments(s)); case .call(let c): out.yield(.call(c)) } }
                }
                out.yield(.done(cut ? .limit : .calls, a)); return out.finish()
            }
            out.yield(.text("You said: ")); out.yield(.text(q + " 🙂")); out.yield(.done(q == "limit" ? .limit : q == "stop" ? .stop("END") : .end, a)); out.finish()
        }
    }
}

@Suite struct ServerTests {
    let echo = Echo()
    struct Got { let status: Int, headers: [String: String], body: Data; var json: JSON { (try? JSON(parsing: String(decoding: body, as: UTF8.self))) ?? nil }; var text: String { String(decoding: body, as: UTF8.self) }
        /// The events of a stream, as (name, data)
        var events: [(String?, JSON)] { text.components(separatedBy: "\n\n").filter { !$0.isEmpty }.compactMap { e in var name: String?, data = ""; for l in e.components(separatedBy: "\n") { if l.hasPrefix("event: ") { name = String(l.dropFirst(7)) } else if l.hasPrefix("data: ") { data = String(l.dropFirst(6)) } }; return data == "[DONE]" ? ("DONE", nil) : (name, (try? JSON(parsing: data)) ?? "broken") } }
    }
    func with<T>(_ s: DoryServer.Settings = .init(), _ f: (URL) async throws -> T) async throws -> T { var s = s; s.port = 0; let server = try DoryServer(echo, s), port = try await server.start(); defer { server.stop() }; return try await f(URL(string: "http://127.0.0.1:\(port)")!) }
    func get(_ u: URL, _ path: String, method: String = "GET", _ headers: [String: String] = [:], body: String? = nil) async throws -> Got {
        var r = URLRequest(url: URL(string: path, relativeTo: u)!); r.httpMethod = method; r.httpBody = body.map { Data($0.utf8) }; for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        let (d, a) = try await URLSession.shared.data(for: r), h = a as! HTTPURLResponse; return Got(status: h.statusCode, headers: Dictionary(uniqueKeysWithValues: h.allHeaderFields.map { (($0.key as! String).lowercased(), $0.value as! String) }), body: d)
    }
    func post(_ path: String, _ body: JSON, _ headers: [String: String] = [:]) async throws -> Got { try await with { try await get($0, path, method: "POST", headers.merging(["Content-Type": "application/json"]) { a, _ in a }, body: body.compact) } }
    func user(_ s: JSON) -> JSON { [["role": "user", "content": s]] }
    static let tool: JSON = ["type": "function", "function": ["name": "add", "description": "Adds", "parameters": ["type": "object", "properties": ["a": ["type": "integer"]]]]]

    // MARK: waiting

    @Test(arguments: [("/v1/chat/completions", "choices"), ("/v1/responses", "response"), ("/v1/messages", "message")]) func streamsGiveSignsOfLife(_ x: (String, String)) async throws {
        var s = DoryServer.Settings(); s.patience = 0.1; let body = { (q: String) -> JSON in ["messages": self.user(.string(q)), "input": .string(q), "stream": true, "max_tokens": 50] }, h = ["Content-Type": "application/json"]
        try await with(s) { (u: URL) async throws -> Void in
            let a = try await get(u, x.0, method: "POST", h, body: body("slow").compact); #expect(a.status == 200); #expect(a.text.hasPrefix(": waiting\n\n")); #expect(a.text.components(separatedBy: ": waiting\n\n").count > 6)
            let rest = a.text.replacingOccurrences(of: ": waiting\n\n", with: ""), whole = Got(status: 200, headers: [:], body: Data(rest.utf8)); #expect(rest.contains("At last")); #expect(whole.events.allSatisfy { $0.1 != "broken" }); #expect(whole.events.first?.1[x.1] != nil)
            let b = try await get(u, x.0, method: "POST", h, body: body("slow and too long").compact); #expect(b.status == 200); let last = Got(status: 200, headers: [:], body: Data(b.text.replacingOccurrences(of: ": waiting\n\n", with: "").utf8)).events.last
            #expect(last?.0 == "error"); #expect(last?.1["error"]?["message"]?.string?.contains("1000") == true)
            #expect(try await get(u, x.0, method: "POST", h, body: body("too long").compact).status == 400)          // in time for a status
            #expect(!(try await get(u, x.0, method: "POST", h, body: body("hi").compact)).text.contains("waiting"))
        }
    }
    @Test func ollamaGivesSignsOfLife() async throws {
        var s = DoryServer.Settings(); s.patience = 0.1
        try await with(s) { (u: URL) async throws -> Void in
            let lines = try await get(u, "/api/chat", method: "POST", ["Content-Type": "application/json"], body: (["messages": user("slow")] as JSON).compact).text.split(separator: "\n").map { try JSON(parsing: String($0)) }
            #expect(lines.count > 6); #expect(lines.compactMap { $0["message"]?["content"]?.string }.joined() == "At last"); #expect(lines.filter { $0["done"] == true }.count == 1)
        }
    }

    /// Answers that come as a whole start with blank lines while the model works. JSON may.
    @Test(arguments: ["/v1/chat/completions", "/v1/completions", "/v1/responses", "/v1/messages", "/api/chat", "/api/generate"]) func wholeAnswersGiveSignsOfLife(_ path: String) async throws {
        var s = DoryServer.Settings(); s.patience = 0.1; let body = { (q: String) -> String in (["messages": self.user(.string(q)), "input": .string(q), "prompt": .string(q), "stream": false, "max_tokens": 50] as JSON).compact }, h = ["Content-Type": "application/json"]
        try await with(s) { (u: URL) async throws -> Void in
            let a = try await get(u, path, method: "POST", h, body: body("slow")); #expect(a.status == 200); #expect(a.headers["content-type"] == "application/json"); #expect(a.text.prefix { $0 == "\n" }.count > 6); #expect(a.json.object != nil); #expect(a.text.contains("At last"))
            let b = try await get(u, path, method: "POST", h, body: body("slow and too long")); #expect(b.status == 200); #expect(b.json["error"]?.compact.contains("1000") == true)           // too late for a status
            #expect(try await get(u, path, method: "POST", h, body: body("too long")).status == 400)
            let c = try await get(u, path, method: "POST", h, body: body("hi")); #expect(c.text.hasPrefix("{")); #expect(c.headers["content-length"] == String(c.body.count))
        }
    }
    @Test func wholeAnswersKeepOldProgramsWaiting() async throws {
        var s = DoryServer.Settings(); s.patience = 0.1; let body = (["messages": user("slow")] as JSON).compact
        try await with(s) { (u: URL) async throws -> Void in                                                          // HTTP/1.0 knows no chunks; the end of the connection ends the answer
            let x = try await raw(u, ["POST /v1/chat/completions HTTP/1.0\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body]); #expect(!x.lowercased().contains("transfer-encoding"))
            let parts = x.components(separatedBy: "\r\n\r\n"); #expect(parts.count == 2); #expect(parts[1].hasPrefix("\n\n\n")); #expect(try JSON(parsing: parts[1])["choices"]?.array?[0]["message"]?["content"] == "At last")
        }
    }

    // MARK: OpenAI, Chat Completions

    @Test func chat() async throws {
        let x = try await post("/v1/chat/completions", ["model": "dory2-4b", "messages": user("hi")]).json, m = x["choices"]?.array?[0]["message"]
        #expect(m?["content"] == "You said: hi 🙂"); #expect(m?["reasoning_content"] == "Let me think."); #expect(x["choices"]?.array?[0]["finish_reason"] == "stop"); #expect(x["object"] == "chat.completion")
        #expect(x["usage"]?["prompt_tokens"] == 7); #expect(x["usage"]?["prompt_tokens_details"]?["cached_tokens"] == 3); #expect(x["usage"]?["completion_tokens_details"]?["reasoning_tokens"] == 3); #expect(x["usage"]?["total_tokens"] == 12)
    }
    @Test func chatStream() async throws {
        let r = try await post("/v1/chat/completions", ["model": "dory2-4b-k2", "messages": user("hi"), "stream": true, "stream_options": ["include_usage": true]]), e = r.events; #expect(r.headers["content-type"]?.hasPrefix("text/event-stream") == true); #expect(echo.last.loops == 2)
        let d = e.compactMap { $0.1["choices"]?.array?.first?["delta"] }; #expect(d.first?["role"] == "assistant"); #expect(d.compactMap { $0["content"]?.string }.joined() == "You said: hi 🙂"); #expect(d.compactMap { $0["reasoning_content"]?.string }.joined() == "Let me think.")
        #expect(e.last?.0 == "DONE"); #expect(e[e.count - 2].1["usage"]?["total_tokens"] == 12); #expect(e[e.count - 3].1["choices"]?.array?[0]["finish_reason"] == "stop"); #expect(Set(e.dropLast().compactMap { $0.1["id"]?.string }).count == 1)
    }
    @Test func chatCallsTools() async throws {
        let whole = try await post("/v1/chat/completions", ["messages": user("call"), "tools": [ServerTests.tool]]).json["choices"]?.array?[0], calls = whole?["message"]?["tool_calls"]?.array
        #expect(whole?["finish_reason"] == "tool_calls"); #expect(whole?["message"]?["content"] == .null); #expect(calls?.count == 2); #expect(calls?[0]["function"]?["arguments"] == #"{"a":1,"b":"zwei"}"#); #expect(calls?[1]["function"]?["arguments"] == "{}"); #expect(echo.last.tools.first?.name == "add")
        let parts = try await post("/v1/chat/completions", ["messages": user("call"), "tools": [ServerTests.tool], "stream": true]).events.flatMap { $0.1["choices"]?.array?.first?["delta"]?["tool_calls"]?.array ?? [] }
        #expect(parts.map { $0["index"]?.int } == [0, 0, 0, 0, 1, 1]); #expect(parts[0] == ["index": 0, "id": "call_1", "type": "function", "function": ["name": "add", "arguments": ""]]); #expect(parts[1] == ["index": 0, "function": ["arguments": #"{"a":"#]])
        #expect(parts[4]["id"] == "call_2"); #expect(parts[4]["function"]?["name"] == "now"); #expect(parts[5]["function"]?["arguments"] == "{}")
    }
    @Test func chatReadsAConversation() async throws {
        let talk: JSON = [["role": "developer", "content": "Be kind."], ["role": "user", "content": [["type": "text", "text": "a"], ["type": "text", "text": "b"]]],
                          ["role": "assistant", "content": nil, "reasoning_content": "hm", "tool_calls": [["id": "x", "type": "function", "function": ["name": "add", "arguments": "{\"a\": 1.50}"]]]], ["role": "tool", "tool_call_id": "x", "content": "3"], ["role": "user", "content": "thanks"]]
        _ = try await post("/v1/chat/completions", ["messages": talk, "temperature": 0, "top_p": 0.5, "seed": 7, "max_tokens": 5, "stop": "END", "logit_bias": ["5": -100], "frequency_penalty": 1, "vllm_xargs": ["num_loops": 3], "chat_template_kwargs": ["enable_thinking": false]])
        guard case .conversation(let m) = echo.last.input else { Issue.record(); return }; let r = echo.last
        #expect(m.map(\.role) == [.system, .user, .assistant, .tool, .user]); #expect(m[1].text == "ab"); #expect(m[2].reasoning == "hm"); #expect(m[2].calls[0].arguments.compact == #"{"a":1.50}"#); #expect(m[3].text == "3")
        #expect(r.sampling.temperature == 0); #expect(r.sampling.topP == 0.5); #expect(r.sampling.seed == 7); #expect(r.limit == 5); #expect(r.stop == ["END"]); #expect(r.sampling.bias == [5: -100]); #expect(r.sampling.frequencyPenalty == 1); #expect(r.loops == 3); #expect(!r.think)
    }
    @Test(arguments: [([:], 32_768), (["thinking_budget": 500], 500), (["thinking_budget": 100_000], 32_768), (["thinking_budget_tokens": -1], 32_768), (["reasoning": ["max_tokens": 9]], 9), (["thinking": ["type": "enabled", "budget_tokens": 1024]], 1024), (["chat_template_kwargs": ["thinking_budget": 7]], 7)] as [(JSON, Int)])
    func reasoningEndsWhereAsked(_ x: (JSON, Int)) async throws {
        for path in ["/v1/chat/completions", "/v1/messages"] { _ = try await post(path, .object([.init("max_tokens", 9), .init("messages", user("hi"))] + x.0.object!)); #expect(echo.last.mostReasoning == x.1) }
        var s = DoryServer.Settings(); s.mostReasoning = nil; try await with(s) { _ = try await get($0, "/api/chat", method: "POST", ["Content-Type": "application/json"], body: #"{"messages": [{"role": "user", "content": "hi"}], "stream": false}"#) }; #expect(echo.last.mostReasoning == nil)
    }
    @Test(arguments: [("none", false, false), ("low", true, true), ("high", true, false)]) func chatThinksAsMuchAsAsked(_ x: (String, Bool, Bool)) async throws { _ = try await post("/v1/chat/completions", ["messages": user("hi"), "reasoning_effort": .string(x.0)]); #expect(echo.last.think == x.1); #expect(echo.last.briefly == x.2) }
    /// Many programs ask for a title with a limit of a dozen tokens and know nothing about reasoning.
    @Test(arguments: ["/v1/chat/completions", "/v1/responses", "/api/chat"]) func answersAtOnceWhereLittleRoomIsLeft(_ path: String) async throws {
        func thinks(_ limit: Int, _ more: [JSON.Member] = []) async throws -> Bool {
            let n = JSON(limit), size: JSON.Member = path == "/api/chat" ? .init("options", ["num_predict": n]) : path == "/v1/responses" ? .init("max_output_tokens", n) : .init("max_tokens", n)
            #expect(try await post(path, .object([.init(path == "/v1/responses" ? "input" : "messages", user("hi")), .init("stream", false), size] + more)).status == 200); return echo.last.think
        }
        let asked: JSON.Member = path == "/api/chat" ? .init("think", true) : path == "/v1/responses" ? .init("reasoning", ["effort": "high"]) : .init("reasoning_effort", "high")
        #expect(try await !thinks(12)); #expect(try await !thinks(Assistant.Request.roomToThink - 1)); #expect(try await thinks(Assistant.Request.roomToThink)); #expect(try await thinks(500, [asked]))
    }
    /// Whoever sets a limit for reasoning wants reasoning.
    @Test(arguments: ["/v1/chat/completions", "/v1/responses", "/api/chat"]) func reasonsInShortAnswersIfToldTo(_ path: String) async throws {
        var s = DoryServer.Settings(); s.reasonsInShortAnswers = true; s.mostReasoning = 500
        let size: JSON.Member = path == "/api/chat" ? .init("options", ["num_predict": 1000]) : path == "/v1/responses" ? .init("max_output_tokens", 1000) : .init("max_tokens", 1000)
        let body = JSON.object([.init(path == "/v1/responses" ? "input" : "messages", user("hi")), .init("stream", false), size])
        let status = try await with(s) { try await get($0, path, method: "POST", ["Content-Type": "application/json"], body: body.compact).status }
        #expect(status == 200); #expect(echo.last.think); #expect(echo.last.mostReasoning == 500)
    }
    /// `dory serve --temperature` and `--top-p` count for programs that say nothing about it, such as pi.
    @Test(arguments: ["/v1/chat/completions", "/v1/completions", "/v1/responses", "/v1/messages", "/api/chat", "/api/generate"]) func samplesAsToldUnlessAskedOtherwise(_ path: String) async throws {
        func ask(_ s: DoryServer.Settings, _ more: [JSON.Member] = []) async throws -> [Double] {
            let body = JSON.object([.init("messages", user("hi")), .init("input", "hi"), .init("prompt", "hi"), .init("max_tokens", 50), .init("stream", false)] + more).compact
            #expect(try await with(s) { try await get($0, path, method: "POST", ["Content-Type": "application/json"], body: body).status } == 200); return [echo.last.sampling.temperature, echo.last.sampling.topP]
        }
        var s = DoryServer.Settings(); #expect(try await ask(s) == [1, 0.95]); s.temperature = 0; s.topP = 0.5; let own: [JSON.Member] = [.init("temperature", 0.7), .init("top_p", 0.9)]
        #expect(try await ask(s) == [0, 0.5]); #expect(try await ask(s, path.hasPrefix("/api") ? [.init("options", .object(own))] : own) == [0.7, 0.9])
    }
    /// The model gets ready for the next question of every conversation.
    @Test(arguments: ["/v1/chat/completions", "/v1/responses", "/v1/messages", "/api/chat"]) func conversationsMayGoOn(_ path: String) async throws {
        for stream in [false, true] { #expect(try await post(path, ["messages": user("hi"), "input": "hi", "max_tokens": 50, "stream": .bool(stream)]).status == 200); #expect(echo.last.goesOn) }
    }
    /// `dory serve --brief` counts for programs that leave open how much to reason, and changes nothing where the model does not reason.
    @Test(arguments: ["/v1/chat/completions", "/v1/responses", "/v1/messages", "/api/chat"]) func reasonsBrieflyUnlessAskedForMore(_ path: String) async throws {
        let claude = path == "/v1/messages", ollama = path == "/api/chat", responses = path == "/v1/responses", on: [JSON.Member] = claude ? [.init("thinking", ["type": "adaptive"])] : []
        func ask(_ briefly: Bool, limit: Int = 4096, _ more: [JSON.Member]) async throws -> [Bool] {
            var s = DoryServer.Settings(); s.briefly = briefly; let n = JSON(limit), size: JSON.Member = ollama ? .init("options", ["num_predict": n]) : .init(responses ? "max_output_tokens" : "max_tokens", n)
            let body = JSON.object([.init(responses ? "input" : "messages", user("hi")), .init("stream", false), size] + more).compact
            #expect(try await with(s) { try await get($0, path, method: "POST", ["Content-Type": "application/json"], body: body).status } == 200); return [echo.last.think, echo.last.briefly]
        }
        func effort(_ e: String) -> [JSON.Member] { claude ? on + [.init("output_config", ["effort": .string(e)])] : [ollama ? .init("think", .string(e)) : responses ? .init("reasoning", ["effort": .string(e)]) : .init("reasoning_effort", .string(e))] }
        #expect(try await ask(false, on) == [true, false]); #expect(try await ask(true, on) == [true, true])
        for (e, short) in [("low", true), ("medium", false), ("high", false)] { #expect(try await ask(true, effort(e)) == [true, short]); #expect(try await ask(false, effort(e)) == [true, short]) }
        #expect(try await ask(true, claude ? [] : effort("none")) == [false, false])                             // no reasoning
        if !claude { #expect(try await ask(true, limit: 500, []) == [false, false]) }                            // too little room for it
        if ollama { #expect(try await ask(true, [.init("think", true)]) == [true, true]); #expect(try await ask(true, [.init("think", false)]) == [false, false]) }
        if path == "/v1/chat/completions" {
            #expect(try await ask(true, [.init("thinking_budget", 0)]) == [true, false]); #expect(try await ask(true, [.init("tools", [ServerTests.tool]), .init("tool_choice", "required")]) == [true, false])
            for (more, short) in [(["enable_thinking": true], true), (["thinking_budget": 4000], true), (["reasoning": ["effort": "high"]], false), (["chat_template_kwargs": ["medium_effort": false]], false)] as [(JSON, Bool)] { #expect(try await ask(true, more.object!) == [true, short]) }
        }
    }
    @Test(arguments: [["reasoning": ["enabled": false]], ["reasoning": ["effort": "none"]], ["thinking": ["type": "disabled"]], ["enable_thinking": false], ["chat_template_kwargs": ["enable_thinking": false]]] as [JSON]) func chatKnowsManyWaysToTurnThinkingOff(_ x: JSON) async throws {
        _ = try await post("/v1/chat/completions", .object([.init("messages", user("hi"))] + x.object!)); #expect(!echo.last.think)
    }
    @Test func chatChoosesTools() async throws {
        let two: JSON = [ServerTests.tool, ["type": "function", "function": ["name": "now"]]]
        for (c, want, count) in [("auto", Prompt.Call.free, 2), ("none", .free, 0), ("required", .some, 2), (["type": "function", "function": ["name": "now"]], .function("now"), 2)] as [(JSON, Prompt.Call, Int)] { _ = try await post("/v1/chat/completions", ["messages": user("hi"), "tools": two, "tool_choice": c]); #expect(echo.last.call == want); #expect(echo.last.tools.count == count) }
        #expect(try await post("/v1/chat/completions", ["messages": user("hi"), "tools": two, "tool_choice": ["type": "function", "function": ["name": "nope"]]]).status == 400)
    }
    @Test func chatRefusesWhatItCannotDo() async throws {
        let cases: [(JSON, Int)] = [(["messages": []], 400), (["model": "gpt-4o", "messages": user("hi")], 404), (["messages": user("hi"), "n": 2], 400), (["messages": user("hi"), "temperature": "hot"], 400), (["messages": user([["type": "image_url", "image_url": ["url": "x"]]])], 400), (["messages": user("too long")], 400), (["messages": user("hi"), "loops": 5], 400), (["messages": user("hi"), "response_format": ["type": "xml"]], 400)]
        for (body, status) in cases { for stream in [false, true] { var b = body; if stream { b = .object(body.object! + [.init("stream", true)]) }; let r = try await post("/v1/chat/completions", b); #expect(r.status == status, "\(body.compact)"); #expect(r.json["error"]?["message"]?.string?.isEmpty == false) } }
        #expect(try await post("/v1/chat/completions", ["messages": user("too long")]).json["error"]?["code"] == "context_length_exceeded")
    }

    // MARK: OpenAI, Completions and Responses

    @Test func completions() async throws {
        let x = try await post("/v1/completions", ["prompt": "Once", "echo": true]).json; #expect(x["choices"]?.array?[0]["text"] == "OnceYou said: Once 🙂"); #expect(x["object"] == "text_completion"); #expect(echo.last.limit == 16)
        #expect(try await post("/v1/completions", ["prompt": ["a", "b"]]).json["choices"]?.array?.map { $0["text"] } == ["You said: a 🙂", "You said: b 🙂"]); #expect(try await post("/v1/completions", ["prompt": [5, 6]]).json["choices"]?.array?[0]["text"] == "You said: <5><6> 🙂")
        let e = try await post("/v1/completions", ["prompt": "Once", "stream": true]).events; #expect(e.compactMap { $0.1["choices"]?.array?.first?["text"]?.string }.joined() == "You said: Once 🙂"); #expect(e.last?.0 == "DONE"); #expect(try await post("/v1/completions", ["prompt": "a", "suffix": "b"]).status == 400)
    }
    @Test func responses() async throws {
        let x = try await post("/v1/responses", ["model": "dory2-4b", "input": "hi", "instructions": "Be brief."]).json, out = x["output"]?.array; #expect(x["status"] == "completed"); #expect(out?.map { $0["type"] } == ["reasoning", "message"]); #expect(out?[1]["content"]?.array?[0]["text"] == "You said: hi 🙂"); #expect(x["usage"]?["output_tokens_details"]?["reasoning_tokens"] == 3)
        guard case .conversation(let m) = echo.last.input else { Issue.record(); return }; #expect(m.map(\.role) == [.system, .user]); let cut = try await post("/v1/responses", ["input": "limit"]).json; #expect(cut["status"] == "incomplete"); #expect(cut["incomplete_details"]?["reason"] == "max_output_tokens")
    }
    @Test func responsesGoOn() async throws {
        try await with { (u: URL) async throws -> Void in
            let h = ["Content-Type": "application/json"], tools: JSON = [["type": "function", "name": "add", "parameters": ["type": "object"]], ["type": "web_search"]]
            let a = try await get(u, "/v1/responses", method: "POST", h, body: (["input": "call", "instructions": "One.", "tools": tools] as JSON).compact).json, id = a["id"]!.string!; #expect(a["output"]?.array?.map { $0["type"] } == ["reasoning", "function_call", "function_call"]); #expect(echo.last.tools.map(\.name) == ["add"])
            _ = try await get(u, "/v1/responses", method: "POST", h, body: (["previous_response_id": .string(id), "instructions": "Two.", "input": [["type": "function_call_output", "call_id": "call_1", "output": "3"]]] as JSON).compact)
            guard case .conversation(let m) = echo.last.input else { Issue.record(); return }; #expect(m.map(\.role) == [.system, .user, .assistant, .tool]); #expect(m[0].text == "Two."); #expect(m[2].calls.count == 2); #expect(m[2].reasoning == "Let me think."); #expect(m[3].text == "3")
            #expect(try await get(u, "/v1/responses/\(id)").json == a); #expect(try await get(u, "/v1/responses/resp_no").status == 404)
        }
    }
    @Test func responsesReadItems() async throws {
        let items: JSON = [["type": "message", "role": "developer", "content": "D"], ["role": "user", "content": [["type": "input_text", "text": "q"]]], ["type": "reasoning", "summary": [["type": "summary_text", "text": "R"]]], ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "A"]]], ["type": "function_call", "call_id": "c", "name": "add", "arguments": "{}"], ["type": "function_call_output", "call_id": "c", "output": [["type": "input_text", "text": "4"]]], ["role": "user", "content": "hi"]]
        _ = try await post("/v1/responses", ["input": items, "text": ["format": ["type": "json_schema", "name": "x", "schema": ["type": "object"]]], "reasoning": ["effort": "low"]])
        guard case .conversation(let m) = echo.last.input else { Issue.record(); return }; #expect(m.map(\.role) == [.system, .user, .assistant, .tool, .user]); #expect(m[2].reasoning == "R"); #expect(m[2].text == "A"); #expect(m[2].calls.first?.name == "add"); #expect(m[3].text == "4"); #expect(echo.last.briefly); #expect(echo.last.format != nil)
    }
    @Test func responsesStream() async throws {
        let e = try await post("/v1/responses", ["input": "hi", "stream": true]).events; #expect(e.allSatisfy { $0.0 == $0.1["type"]?.string }); #expect(e.map { $0.1["sequence_number"]?.int } == Array(0..<e.count))
        #expect(e.map { $0.0! } == ["created", "in_progress", "output_item.added", "content_part.added", "reasoning_text.delta", "reasoning_text.delta", "reasoning_text.done", "content_part.done", "output_item.done", "output_item.added", "content_part.added", "output_text.delta", "output_text.delta", "output_text.done", "content_part.done", "output_item.done", "completed"].map { "response." + $0 })
        #expect(e.last?.1["response"]?["output"]?.array?[1]["content"]?.array?[0]["text"] == "You said: hi 🙂"); let c = try await post("/v1/responses", ["input": "call", "stream": true, "tools": [["type": "function", "name": "add"]]]).events
        #expect(c.filter { $0.0 == "response.function_call_arguments.done" }.map { $0.1["arguments"] } == [#"{"a":1,"b":"zwei"}"#, "{}"]); #expect(c.filter { $0.0 == "response.output_item.done" }.map { $0.1["output_index"]?.int } == [0, 1, 2])
        let own = c.drop { $0.1["item"]?["type"] != "function_call" }.prefix(6), id = own.first?.1["item"]?["id"]; #expect(own.map { $0.0! } == ["output_item.added", "function_call_arguments.delta", "function_call_arguments.delta", "function_call_arguments.delta", "function_call_arguments.done", "output_item.done"].map { "response." + $0 })
        #expect(own.first?.1["item"] == ["id": id!, "type": "function_call", "status": "in_progress", "call_id": "call_1", "name": "add", "arguments": ""]); #expect(own.allSatisfy { ($0.1["item_id"] ?? $0.1["item"]?["id"]) == id && $0.1["output_index"] == 1 }); #expect(own.last?.1["item"]?["arguments"] == #"{"a":1,"b":"zwei"}"#)
    }

    @Test func responsesSummarise() async throws {
        let ask: [JSON.Member] = [.init("input", "hi"), .init("reasoning", ["summary": "auto"]), .init("include", ["reasoning.encrypted_content"]), .init("store", false)]
        let e = try await post("/v1/responses", .object(ask + [.init("stream", true)])).events, names = e.map { $0.0! }; #expect(!names.contains { $0.contains("reasoning_text") }); #expect(e.map { $0.1["sequence_number"]?.int } == Array(0..<e.count))
        #expect(names[2...8] == ["response.output_item.added", "response.reasoning_summary_part.added", "response.reasoning_summary_text.delta", "response.reasoning_summary_text.delta", "response.reasoning_summary_text.done", "response.reasoning_summary_part.done", "response.output_item.done"][...])
        var item = try await post("/v1/responses", .object(ask)).json["output"]!.array![0]; #expect(item["summary"]?.array?[0]["text"] == "Let me think."); #expect(item == e[8].1["item"].map { .object($0.object!.map { $0.key == "id" ? .init("id", item["id"]!) : $0 }) })
        item = .object(item.object!.map { $0.key == "summary" ? .init("summary", []) : $0 }); _ = try await post("/v1/responses", ["input": [["role": "user", "content": "q"], item, ["role": "assistant", "content": "A"], ["role": "user", "content": "hi"]]])
        guard case .conversation(let m) = echo.last.input else { Issue.record(); return }; #expect(m[1].reasoning == "Let me think."); #expect(m[1].text == "A")
    }

    // MARK: Anthropic

    @Test func messages() async throws {
        let x = try await post("/v1/messages", ["model": "dory2-4b", "max_tokens": 50, "system": [["type": "text", "text": "S", "cache_control": ["type": "ephemeral"]]], "messages": user("hi"), "thinking": ["type": "enabled", "budget_tokens": 1024]]).json
        #expect(x["content"]?.array?.map { $0["type"] } == ["thinking", "text"]); #expect(x["content"]?.array?[1]["text"] == "You said: hi 🙂"); #expect(x["stop_reason"] == "end_turn"); #expect(x["usage"]?["input_tokens"] == 4); #expect(x["usage"]?["cache_read_input_tokens"] == 3)
        let plain = try await post("/v1/messages", ["max_tokens": 50, "messages": user("stop"), "stop_sequences": ["END"]]).json; #expect(plain["content"]?.array?.count == 1); #expect(plain["stop_reason"] == "stop_sequence"); #expect(plain["stop_sequence"] == "END"); #expect(!echo.last.think); #expect(echo.last.stop == ["END"])
        let no = try await post("/v1/messages", ["messages": user("hi")]); #expect(no.status == 400); #expect(no.json["type"] == "error"); #expect(no.json["error"]?["type"] == "invalid_request_error"); #expect(try await post("/v1/messages/count_tokens", ["messages": user("hi")]).json == ["input_tokens": 7])
    }
    @Test func messagesWithTools() async throws {
        let talk: JSON = [["role": "user", "content": "q"], ["role": "assistant", "content": [["type": "thinking", "thinking": "T", "signature": ""], ["type": "text", "text": "A"], ["type": "tool_use", "id": "t1", "name": "add", "input": ["a": 1]]]], ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t1", "content": [["type": "text", "text": "2"]]], ["type": "tool_result", "tool_use_id": "t2", "is_error": true, "content": "bad"], ["type": "text", "text": "call"]]]]
        let x = try await post("/v1/messages", ["max_tokens": 50, "messages": talk, "tools": [["name": "add", "description": "Adds", "input_schema": ["type": "object"]]], "tool_choice": ["type": "any"]]).json
        guard case .conversation(let m) = echo.last.input else { Issue.record(); return }; #expect(m.map(\.role) == [.user, .assistant, .tool, .tool, .user]); #expect(m[1].reasoning == "T"); #expect(m[1].calls[0].arguments == ["a": 1]); #expect(m[3].text == "Error: bad"); #expect(echo.last.call == .function("add"))
        #expect(x["stop_reason"] == "tool_use"); #expect(x["content"]?.array?.map { $0["type"] } == ["tool_use", "tool_use"]); #expect(x["content"]?.array?[0]["input"] == ["a": 1, "b": "zwei"])
    }
    @Test func messagesStream() async throws {
        let e = try await post("/v1/messages", ["max_tokens": 50, "messages": user("call"), "stream": true, "thinking": ["type": "adaptive"], "tools": [["name": "add", "input_schema": [:]]]]).events; #expect(e.allSatisfy { $0.0 == $0.1["type"]?.string })
        #expect(e.map { $0.0! } == ["message_start", "content_block_start", "content_block_delta", "content_block_delta", "content_block_delta", "content_block_stop", "content_block_start", "content_block_delta", "content_block_delta", "content_block_delta", "content_block_stop", "content_block_start", "content_block_delta", "content_block_stop", "message_delta", "message_stop"])
        #expect(e.filter { $0.0 == "content_block_start" }.map { $0.1["index"]?.int } == [0, 1, 2]); #expect(e[6].1["content_block"] == ["type": "tool_use", "id": "toolu_1", "name": "add", "input": [:]]); #expect(e[7...9].compactMap { $0.1["delta"]?["partial_json"]?.string } == [#"{"a":"#, #"1,"b":"zw"#, #"ei"}"#])
        #expect(e[14].1["delta"]?["stop_reason"] == "tool_use"); #expect(e[14].1["usage"]?["output_tokens"] == 5)
    }

    // MARK: calls while they are being written

    /// A question for one of the APIs, with a tool in the form in which it takes one
    func ask(_ path: String, _ q: String, stream: Bool) -> JSON {
        let form: JSON = ["type": "object", "properties": ["path": ["type": "string"], "content": ["type": "string"], "lines": ["type": "integer"]]], tool: JSON = path == "/v1/messages" ? ["name": "write", "input_schema": form] : path == "/v1/responses" ? ["type": "function", "name": "write", "parameters": form] : ["type": "function", "function": ["name": "write", "parameters": form]]
        return [path == "/v1/responses" ? "input" : "messages": user(.string(q)), path == "/v1/responses" ? "max_output_tokens" : "max_tokens": 5000, "tools": [tool], "stream": .bool(stream)]
    }
    /// The calls in a stream, put together as a program would do it: each piece belongs to the call that was announced before.
    func calls(_ path: String, _ events: [(String?, JSON)]) -> [(id: String?, name: String?, pieces: [String])] {
        var all: [(id: String?, name: String?, pieces: [String])] = [], at: JSON?
        func begin(_ id: JSON?, _ name: JSON?) { all.append((id?.string, name?.string, [])) }
        func add(_ s: JSON?) { #expect(!all.isEmpty); if !all.isEmpty { all[all.count - 1].pieces.append(s?.string ?? "?") } }
        for (_, e) in events {
            for t in e["choices"]?.array?.first?["delta"]?["tool_calls"]?.array ?? [] {
                if t["id"] != nil { begin(t["id"], t["function"]?["name"]); #expect(t["function"]?["arguments"] == "") } else { add(t["function"]?["arguments"]) }; #expect(t["index"]?.int == all.count - 1)
            }
            switch e["type"]?.string {
            case "content_block_start" where e["content_block"]?["type"] == "tool_use": begin(e["content_block"]?["id"], e["content_block"]?["name"]); at = e["index"]
            case "content_block_delta" where e["delta"]?["type"] == "input_json_delta": add(e["delta"]?["partial_json"]); #expect(e["index"] == at)
            case "response.output_item.added" where e["item"]?["type"] == "function_call": begin(e["item"]?["call_id"], e["item"]?["name"]); at = e["item"]?["id"]
            case "response.function_call_arguments.delta": add(e["delta"]); #expect(e["item_id"] == at)
            default: break
            }
        }
        return all
    }
    /// The same from an answer that comes as a whole
    func calls(_ path: String, _ x: JSON) -> [(name: String?, arguments: String?)] {
        switch path {
        case "/v1/messages": return (x["content"]?.array ?? []).filter { $0["type"] == "tool_use" }.map { ($0["name"]?.string, $0["input"]?.compact) }
        case "/v1/responses": return (x["output"]?.array ?? []).filter { $0["type"] == "function_call" }.map { ($0["name"]?.string, $0["arguments"]?.string) }
        default: return (x["choices"]?.array?[0]["message"]?["tool_calls"]?.array ?? []).map { ($0["function"]?["name"]?.string, $0["function"]?["arguments"]?.string) }
        }
    }
    @Test(arguments: ["/v1/chat/completions", "/v1/responses", "/v1/messages"]) func callsComeWhileTheyAreWritten(_ path: String) async throws {
        let content = "# \"Title\"\n\n\tC:\\new 👍🏽 é\r\n</parameter>\n</function>\n\n", talk = "Two files.<tool_call>\n<function=write>\n<parameter=path>\na b.md\n</parameter>\n<parameter=content>\n\(content)\n</parameter>\n<parameter=lines>\n12\n</parameter>\n</function>\n"
            + "<tool_call>\n<function=write>\n<parameter=content>\nshort\n</parameter>\n</function>\n<tool_call>\n<function=now>\n</function>\n"
        let want: [JSON] = [["path": "a b.md", "content": .string(content), "lines": 12], ["content": "short"], [:]], events = try await post(path, ask(path, talk, stream: true)).events, parts = calls(path, events), whole = calls(path, try await post(path, ask(path, talk, stream: false)).json)
        #expect(events.allSatisfy { $0.1 != "broken" }); #expect(parts.map(\.name) == ["write", "write", "now"]); #expect(Set(parts.map(\.id)).count == 3); #expect(parts[0].pieces.count > 10); #expect(parts.allSatisfy { !$0.pieces.contains("") })
        #expect(parts.map { $0.pieces.joined() } == want.map(\.compact)); #expect(whole.map(\.arguments) == want.map(\.compact)); #expect(whole.map(\.name) == parts.map(\.name))
        if path == "/v1/responses" { #expect(calls(path, events.last!.1["response"]!).map(\.arguments) == want.map(\.compact)); #expect(events.filter { $0.0 == "response.function_call_arguments.done" }.map { $0.1["arguments"] } == want.map { .string($0.compact) }) }
    }
    /// Ollama's own API has no pieces of calls.
    @Test func ollamaSendsCallsAsAWhole() async throws {
        let ask: JSON = ["messages": user("<tool_call>\n<function=write>\n<parameter=content>\na long text\n</parameter>\n</function>\n"), "think": false], lines = try await post("/api/chat", ask).text.split(separator: "\n").map { try JSON(parsing: String($0)) }
        #expect(lines.count == 2); #expect(lines[0]["message"]?["tool_calls"]?.array?.map { $0["function"] } == [["name": "write", "arguments": ["content": "a long text"]]]); #expect(lines[1]["done"] == true)
    }
    @Test(arguments: ["/v1/chat/completions", "/v1/responses", "/v1/messages"]) func stopsTheModelWhenTheClientLeavesInTheMiddleOfACall(_ path: String) async throws {
        try await with { (u: URL) async throws -> Void in
            var r = URLRequest(url: URL(string: path, relativeTo: u)!); r.httpMethod = "POST"; r.httpBody = Data(ask(path, "call forever", stream: true).compact.utf8)
            let s = URLSession(configuration: .ephemeral), (bytes, _) = try await s.bytes(for: r); var n = 0; for try await l in bytes.lines where l.hasPrefix("data: ") && l.contains("on and ") { n += 1; if n > 5 { break } }; #expect(n > 5); #expect(!echo.stopped); s.invalidateAndCancel()
            for _ in 0..<200 where !echo.stopped { try await Task.sleep(nanoseconds: 10_000_000) }; #expect(echo.stopped)
            #expect(calls(path, try await get(u, path, method: "POST", body: ask(path, "call", stream: true).compact).events).map { $0.pieces.joined() } == [#"{"a":1,"b":"zwei"}"#, "{}"])          // and it is there for the next one
        }
    }

    // MARK: calls that the limit cuts off

    /// An answer with a whole call, and one that ends in the middle of a call
    private static let one = "<tool_call>\n<function=write>\n<parameter=path>\na.txt\n</parameter>\n</function>\n", half = "<tool_call>\n<function=write>\n<parameter=path>\nb.html\n</parameter>\n<parameter=content>\n<style>\n\"b✂"
    private static let whole = #"{"path":"a.txt"}"#, open = #"{"path":"b.html","content":"<style>\n\""#

    /// What there is of the call comes, but its JSON text stays open, and the answer says that the limit was reached. Otherwise an agent would write half a file. Whole calls before it are not harmed.
    @Test(arguments: ["/v1/chat/completions", "/v1/responses", "/v1/messages"], [true, false]) func saysWhenACallWasCutOff(_ path: String, _ stream: Bool) async throws {
        for (q, want, said) in [("I write it." + Self.half, [Self.open], "I write it."), (Self.half, [Self.open], ""), (Self.one + Self.half, [Self.whole, Self.open], ""), ("<tool_call>\n<function=write>\n✂", ["{"], ""), (Self.one + "<tool_call>\n<function=wri✂", [Self.whole], "")] {
            let got = try await post(path, ask(path, q, stream: stream)), events = got.events.map(\.1), x = got.json; var reasons: [JSON], text: String
            if stream {
                #expect(calls(path, got.events).map { $0.pieces.joined() } == want); text = events.compactMap { ($0["choices"]?.array?.first?["delta"]?["content"] ?? ($0["type"] == "response.output_text.delta" ? $0["delta"] : $0["delta"]?["text"]))?.string }.joined()
                reasons = events.compactMap { $0["choices"]?.array?.first?["finish_reason"] ?? $0["delta"]?["stop_reason"] ?? $0["response"]?["incomplete_details"]?["reason"] }.filter { $0 != nil }
            } else {
                // Where the arguments are an object, half of them would look whole. So they are missing, as with Anthropic.
                #expect(calls(path, x).map(\.arguments) == want.map { path == "/v1/messages" && $0.last != "}" ? "{}" : $0 }); #expect(calls(path, x).allSatisfy { $0.name == "write" })
                let message = x["choices"]?.array?[0]["message"], parts = path == "/v1/responses" ? x["output"]?.array?.filter { $0["type"] == "message" }.flatMap { $0["content"]?.array ?? [] } : x["content"]?.array
                text = message.map { $0["content"]?.string ?? "" } ?? (parts ?? []).compactMap { $0["text"]?.string }.joined(); if let message { #expect((message["content"] == JSON.null) == said.isEmpty) }
                reasons = [x["choices"]?.array?[0]["finish_reason"] ?? x["stop_reason"] ?? x["incomplete_details"]?["reason"] ?? "?"]
            }
            #expect(reasons == [path == "/v1/chat/completions" ? "length" : path == "/v1/messages" ? "max_tokens" : "max_output_tokens"], "\(q)"); #expect(text == said)
        }
    }
    /// OpenAI ends the item of such a call like any other one, but calls it incomplete.
    @Test func responsesCallItIncomplete() async throws {
        func short(_ items: JSON?) -> [[String?]] { (items?.array ?? []).filter { $0["type"] != "reasoning" }.map { [$0["type"]?.string, $0["status"]?.string, $0["arguments"]?.string ?? $0["content"]?.array?[0]["text"]?.string] } }
        for (q, want) in [("I write it." + Self.half, [["message", "completed", "I write it."], ["function_call", "incomplete", Self.open]]), (Self.half, [["function_call", "incomplete", Self.open]]),
                          (Self.one + Self.half, [["function_call", "completed", Self.whole], ["function_call", "incomplete", Self.open]]), (Self.one + "<tool_call>\n✂", [["function_call", "completed", Self.whole]]), ("limit", [["message", "incomplete", "You said: limit 🙂"]])] {
            let x = try await post("/v1/responses", ask("/v1/responses", q, stream: false)).json; #expect(x["status"] == "incomplete"); #expect(short(x["output"]) == want)
            let e = try await post("/v1/responses", ask("/v1/responses", q, stream: true)).events, last = try #require(e.last); #expect(last.0 == "response.incomplete" && last.1["response"]?["status"] == "incomplete"); #expect(short(last.1["response"]?["output"]) == want)
            #expect(JSON.array(e.filter { $0.0 == "response.output_item.done" }.compactMap { $0.1["item"] }) == last.1["response"]?["output"]); #expect(e.filter { $0.0 == "response.function_call_arguments.done" }.map { $0.1["arguments"]?.string } == want.filter { $0[0] == "function_call" }.map { $0[2] })
        }
    }
    /// The model never made the call, so it does not find it in the conversation when that goes on.
    @Test(arguments: [true, false]) func responsesForgetTheCallThatWasCutOff(_ stream: Bool) async throws {
        try await with { (u: URL) async throws -> Void in
            let got = try await get(u, "/v1/responses", method: "POST", body: ask("/v1/responses", "Both." + Self.one + Self.half, stream: stream).compact), id = try #require((stream ? got.events.last?.1["response"] : got.json)?["id"])
            _ = try await get(u, "/v1/responses", method: "POST", body: (["previous_response_id": id, "input": "Go on."] as JSON).compact)
            guard case .conversation(let m) = echo.last.input else { Issue.record(); return }; #expect(m.map(\.role) == [.user, .assistant, .user]); #expect(m[1].text == "Both."); #expect(m[1].calls.map(\.arguments.compact) == [Self.whole])
        }
    }
    /// A program can keep such a call and send it back with what it says about it, as Codex does. That must not stop the conversation. The model then sees what it had written.
    @Test func takesBackACallThatWasCutOff() async throws {
        let said: JSON = "Cut off. Try again.", text: JSON = .string(Self.open), q: JSON = ["role": "user", "content": "Write it."]
        for (path, talk, want) in [
            ("/v1/chat/completions", ["messages": [q, ["role": "assistant", "content": nil, "tool_calls": [["id": "x", "type": "function", "function": ["name": "write", "arguments": text]]]], ["role": "tool", "tool_call_id": "x", "content": said]]], ["arguments": text]),
            ("/v1/responses", ["input": [q, ["type": "function_call", "id": "fc_1", "status": "incomplete", "call_id": "x", "name": "write", "arguments": text], ["type": "function_call_output", "call_id": "x", "output": said]]], ["arguments": text]),
            ("/v1/messages", ["max_tokens": 9, "messages": [q, ["role": "assistant", "content": [["type": "tool_use", "id": "x", "name": "write", "input": [:]]]], ["role": "user", "content": [["type": "tool_result", "tool_use_id": "x", "is_error": true, "content": said]]]]], [:]),
        ] as [(String, JSON, JSON)] {
            #expect(try await post(path, talk).status == 200, "\(path)"); guard case .conversation(let m) = echo.last.input else { Issue.record(); return }
            #expect(m.map(\.role) == [.user, .assistant, .tool], "\(path)"); #expect(m[1].calls.map(\.name) == ["write"] && m[1].calls[0].arguments == want, "\(path)"); #expect(m[2].text.contains("Cut off."), "\(path)")
        }
    }
    /// With Anthropic, only the block of a call that was cut off has no end. Claude Code then drops the call and goes on by itself.
    @Test func messagesDoNotEndTheBlockOfACallThatWasCutOff() async throws {
        for (q, begun, ended) in [("I write it." + Self.half, 2, [0]), (Self.one + Self.half, 2, [0]), ("<tool_call>\n<function=write>\n✂", 1, []), ("I write it.<tool_call>\n<func✂", 1, [0]), ("limit", 1, [0])] {
            let e = try await post("/v1/messages", ask("/v1/messages", q, stream: true)).events; func blocks(_ kind: String) -> [Int?] { e.filter { $0.0 == kind }.map { $0.1["index"]?.int } }
            #expect(blocks("content_block_start") == Array(0..<begun) && blocks("content_block_stop") == ended, "\(q)"); #expect(e.suffix(2).map(\.0) == ["message_delta", "message_stop"])
        }
    }
    /// Ollama's own API sends the arguments as an object, which always looks whole. So the call is not there at all.
    @Test(arguments: [true, false]) func ollamaLeavesOutACallThatWasCutOff(_ stream: Bool) async throws {
        for (q, want) in [("I write it." + Self.half, []), (Self.one + Self.half, [["path": "a.txt"]])] as [(String, [JSON])] {
            let lines = try await post("/api/chat", ["messages": user(.string(q)), "think": false, "stream": .bool(stream)]).text.split(separator: "\n").map { try JSON(parsing: String($0)) }
            let calls: [JSON] = lines.flatMap { $0["message"]?["tool_calls"]?.array ?? [] }, given: [JSON] = calls.compactMap { $0["function"]?["arguments"] }; #expect(given == want && calls.count == want.count)
            #expect(lines.last?["done_reason"] == "length" && lines.last?["done"] == true); #expect(lines.compactMap { $0["message"]?["content"]?.string }.joined() == (want.isEmpty ? "I write it." : ""))
        }
    }

    // MARK: Ollama

    @Test func ollama() async throws {
        let r = try await post("/api/chat", ["model": "dory2-4b:latest", "messages": user("hi"), "think": true, "options": ["num_predict": 9, "temperature": 0.5, "stop": ["X"]]]), lines = r.text.split(separator: "\n").map { try! JSON(parsing: String($0)) }; #expect(r.headers["content-type"] == "application/x-ndjson")
        #expect(lines.compactMap { $0["message"]?["content"]?.string }.joined() == "You said: hi 🙂"); #expect(lines.compactMap { $0["message"]?["thinking"]?.string }.joined() == "Let me think."); #expect(lines.last?["done"] == true); #expect(lines.last?["eval_count"] == 5); #expect(lines.dropLast().allSatisfy { $0["done"] == false }); #expect(echo.last.limit == 9); #expect(echo.last.stop == ["X"])
        let c = try await post("/api/chat", ["messages": user("call"), "tools": [ServerTests.tool], "stream": false, "think": false]).json; #expect(c["message"]?["tool_calls"]?.array?[0]["function"]?["arguments"] == ["a": 1, "b": "zwei"]); #expect(!echo.last.think)
        #expect(try await post("/api/generate", ["prompt": "hi", "system": "S", "stream": false, "format": "json"]).json["response"] == "You said: hi 🙂"); #expect(echo.last.format != nil); _ = try await post("/api/generate", ["prompt": "hi", "raw": true, "stream": false]); if case .text(let s) = echo.last.input { #expect(s == "hi") } else { Issue.record() }
        #expect(try await post("/api/chat", ["model": "llama3", "messages": user("hi")]).json["error"]?.string?.contains("llama3") == true); #expect(try await post("/api/show", ["model": "dory2-4b"]).json["capabilities"]?.array?.contains("tools") == true)
        try await with { (u: URL) async throws -> Void in #expect(try await get(u, "/api/tags").json["models"]?.array?.first?["name"] == "dory2-4b:latest"); #expect(try await get(u, "/api/version").json["version"] != nil); #expect(try await get(u, "/api/ps").json["models"]?.array?.count == 1) }
    }

    // MARK: HTTP

    @Test func listsModels() async throws { var s = DoryServer.Settings(); s.aliases = ["gpt-4o"]; try await with(s) { (u: URL) async throws -> Void in #expect(try await get(u, "/v1/models").json["data"]?.array?.count == 6); let k4 = try await get(u, "/v1/models/dory2-4b-k4").json; #expect(k4["display_name"] == "Dory2.0-4B, 4 loops"); #expect(k4["context_window"] == 1000); #expect(k4["capabilities"]?.array?.contains("tools") == true); #expect(k4["architecture"]?["output_modalities"] == ["text"]); #expect(k4["supported_parameters"]?.array?.contains("tools") == true); #expect(try await get(u, "/v1/models/x").status == 404); #expect(try await get(u, "/v1/models/gpt-4o").status == 200); #expect(try await get(u, "/nothing").status == 404); #expect(try await get(u, "/v1/chat/completions").status == 405); #expect(try await get(u, "/health").json == ["status": "ok"]); #expect(try await get(u, "/", method: "HEAD").status == 200) } }
    /// A program with a fixed name may look for it in the list first.
    @Test func listsTheNamesItWasGiven() async throws {
        var s = DoryServer.Settings(); s.aliases = ["openai/GPT-oss-20b", "qwen3:8b", "llama3:latest", "dory2-4b-k1"]
        try await with(s) { (u: URL) async throws -> Void in
            #expect(try await get(u, "/v1/models").json["data"]?.array?.compactMap { $0["id"]?.string } == API.models + ["openai/GPT-oss-20b", "qwen3:8b", "llama3:latest"])
            #expect(try await get(u, "/api/tags").json["models"]?.array?.suffix(3).compactMap { $0["name"]?.string } == ["openai/GPT-oss-20b:latest", "qwen3:8b", "llama3:latest"])
            for n in ["openai/gpt-oss-20b", "openai/GPT-oss-20b:latest", "qwen3:8b", "llama3:latest"] {
                let ask: JSON = ["model": .string(n), "messages": user("hi")]
                #expect(try await get(u, "/v1/models/" + n).status == 200); #expect(try await get(u, "/v1/chat/completions", method: "POST", ["Content-Type": "application/json"], body: ask.compact).status == 200)
            }
            #expect(try await get(u, "/v1/models/qwen3").status == 404)
        }
    }
    @Test(arguments: ["/v1/v1/chat/completions", "/chat/completions", "/v1/chat/completions/"]) func forgivesAddresses(_ path: String) async throws { #expect(try await post(path, ["messages": user("hi")]).status == 200); #expect(API.path("/") == "/"); #expect(API.path("/v1/api/chat") == "/api/chat") }
    @Test func asksForTheKey() async throws {
        var s = DoryServer.Settings(); s.key = "secret"
        try await with(s) { (u: URL) async throws -> Void in #expect(try await get(u, "/v1/models").status == 401); #expect(try await get(u, "/v1/models", ["Authorization": "Bearer wrong!"]).status == 401); #expect(try await get(u, "/v1/models", ["Authorization": "Bearer secret"]).status == 200); #expect(try await get(u, "/v1/models", ["x-api-key": "secret"]).status == 200); #expect(try await get(u, "/health").status == 200) }
    }
    @Test func keepsStrangePagesOut() async throws {
        var s = DoryServer.Settings(); s.origins = ["https://chat.example"]
        try await with(s) { (u: URL) async throws -> Void in
            #expect(try await get(u, "/v1/models", ["Origin": "https://evil.example"]).status == 403); #expect(try await get(u, "/v1/models", ["Origin": "https://localhost.evil.example"]).status == 403); #expect(try await get(u, "/v1/models", ["Origin": "null"]).status == 403)
            #expect(try await get(u, "/v1/models", ["Origin": "chrome-extension://abc"]).json["error"]?["message"]?.string?.hasSuffix("dory serve --allow-origin chrome-extension://abc") == true)
            for o in ["http://localhost:3000", "https://chat.example", "app://obsidian.md"] { #expect(try await get(u, "/v1/models", ["Origin": o]).headers["access-control-allow-origin"] == o) }
            let p = try await get(u, "/v1/chat/completions", method: "OPTIONS", ["Origin": "http://localhost:3000", "Access-Control-Request-Headers": "authorization,content-type"]); #expect(p.status == 204); #expect(p.headers["access-control-allow-headers"] == "authorization,content-type")
        }
    }
    /// Many clients send null for what they leave open.
    @Test(arguments: [
        ("/v1/chat/completions", ["messages": [["role": "user", "content": "hi"]]], ["tools", "tool_choice", "stop", "temperature", "top_p", "max_tokens", "max_completion_tokens", "stream", "stream_options", "response_format", "seed", "reasoning_effort", "n", "logprobs", "logit_bias", "chat_template_kwargs"]),
        ("/v1/completions", ["prompt": "hi"], ["stop", "temperature", "max_tokens", "stream", "suffix", "logprobs", "echo", "n", "best_of"]),
        ("/v1/responses", ["input": "hi"], ["tools", "tool_choice", "instructions", "max_output_tokens", "temperature", "reasoning", "text", "previous_response_id", "stream", "store"]),
        ("/v1/messages", ["max_tokens": 9, "messages": [["role": "user", "content": "hi"]]], ["tools", "tool_choice", "system", "stop_sequences", "temperature", "top_k", "thinking", "stream"]),
        ("/api/chat", ["stream": false, "messages": [["role": "user", "content": "hi"]]], ["tools", "options", "format", "think", "keep_alive"]),
        ("/api/generate", ["stream": false, "prompt": "hi"], ["system", "options", "format", "think", "suffix", "images"]),
    ] as [(String, JSON, [String])]) func takesNullAsNotGiven(_ x: (String, JSON, [String])) async throws {
        try await with { (u: URL) async throws -> Void in
            for k in x.2 { let r = try await get(u, x.0, method: "POST", body: JSON.object(x.1.object! + [.init(k, .null)]).compact); #expect(r.status == 200, "\(x.0) with \(k): null") }
        }
    }
    @Test func refusesBrokenBodies() async throws { try await with { (u: URL) async throws -> Void in for b in ["", "{", "[1]", "nothing"] { let r = try await get(u, "/v1/chat/completions", method: "POST", body: b); #expect(r.status == 400, "\(b)") } } }
    @Test func stopsTheModelWhenTheClientLeaves() async throws {
        try await with { (u: URL) async throws -> Void in
            var r = URLRequest(url: URL(string: "/v1/chat/completions", relativeTo: u)!); r.httpMethod = "POST"; r.httpBody = Data((["messages": user("forever"), "stream": true] as JSON).compact.utf8)
            let s = URLSession(configuration: .ephemeral), (bytes, _) = try await s.bytes(for: r); var n = 0; for try await _ in bytes.lines { n += 1; if n > 5 { break } }; s.invalidateAndCancel()
            for _ in 0..<200 where !echo.stopped { try await Task.sleep(nanoseconds: 10_000_000) }; #expect(echo.stopped)
            r.httpBody = Data((["messages": user("forever")] as JSON).compact.utf8); let q = r, t = Task { try await URLSession.shared.data(for: q) }          // also if it waits for the whole answer
            for _ in 0..<200 where echo.stopped { try await Task.sleep(nanoseconds: 10_000_000) }; try await Task.sleep(nanoseconds: 100_000_000); #expect(!echo.stopped); t.cancel()
            for _ in 0..<200 where !echo.stopped { try await Task.sleep(nanoseconds: 10_000_000) }; #expect(echo.stopped)
        }
    }
    /// What arrives for bytes sent as they are, in the given parts.
    func raw(_ u: URL, _ parts: [String]) async throws -> String {
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(u.port!))!, using: .tcp); c.start(queue: .global()); defer { c.cancel() }
        for p in parts { c.send(content: Data(p.utf8), completion: .idempotent); try await Task.sleep(nanoseconds: 30_000_000) }
        var all = Data(); while true { let (d, end): (Data?, Bool) = await withCheckedContinuation { k in c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, e, x in k.resume(returning: (d, e || x != nil)) } }; if let d { all += d }; if end { return String(decoding: all, as: UTF8.self) } }
    }
    @Test func readsHTTPInPieces() async throws {
        try await with { (u: URL) async throws -> Void in
            let body = (["messages": user("ünïcode")] as JSON).compact, n = body.utf8.count, half = String(body.prefix(20)), rest = String(body.dropFirst(20))
            #expect(try await raw(u, ["POST /v1/chat/comple", "tions HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Le", "ngth: \(n)\r\n\r\n" + half, rest]).contains("You said: ünïcode"))
            #expect(try await raw(u, ["POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n\(String(half.utf8.count, radix: 16))\r\n\(half)\r\n", "\(String(rest.utf8.count, radix: 16));x=y\r\n\(rest)\r\n0\r\n\r\n"]).contains("You said: ünïcode"))
            let two = try await raw(u, ["GET /health HTTP/1.1\r\nHost: x\r\n\r\nGET /health HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"]); #expect(two.components(separatedBy: "HTTP/1.1 200").count == 3)           // two at once
            #expect(try await raw(u, ["GET /health HTTP/1.0\r\n\r\n"]).contains("200")); #expect(try await raw(u, ["nonsense\r\n\r\n"]).contains("400")); #expect(try await raw(u, ["POST /v1/messages HTTP/1.1\r\nContent-Length: 99999999999\r\n\r\n"]).contains("413"))
            #expect(try await raw(u, ["POST /v1/messages HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n"]).contains("400")); #expect(try await raw(u, ["GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 70_000) + "\r\n\r\n"]).contains("431"))
        }
    }
    @Test func answersManyAtOnce() async throws {
        try await with { (u: URL) async throws -> Void in try await withThrowingTaskGroup(of: Bool.self) { g in for i in 0..<60 { g.addTask { try await self.get(u, "/v1/chat/completions", method: "POST", body: (["messages": self.user(.string("n\(i)"))] as JSON).compact).text.contains("You said: n\(i) ") } }; for try await ok in g { #expect(ok) } } }
    }
}
