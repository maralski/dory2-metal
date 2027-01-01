// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

/// What answers the requests: the model, or a stand-in for tests. It has to send a call in pieces, too, and not only as a whole; see `Assistant.Output`.
public protocol Backend: Sendable {
    func respond(to request: Assistant.Request) -> AsyncThrowingStream<Assistant.Output, Error>
    func tokens(of request: Assistant.Request) -> [Int]
    func text(of tokens: [Int]) -> String
    var context: Int { get }
}
extension Assistant: Backend { public nonisolated func text(of tokens: [Int]) -> String { tokenizer.decode(tokens) } }

/// Serves the model over HTTP, in the forms that programs already know: OpenAI (Chat Completions, Completions, Responses), Anthropic (Messages) and Ollama.
public final class DoryServer: Sendable {
    public struct Settings: Sendable {
        public var host = "127.0.0.1", port: UInt16 = 8427
        /// Without a key, everybody who can reach the port may use the model.
        public var key: String?
        /// Further names under which programs may ask for the model.
        public var aliases: [String] = []
        /// Web pages from these addresses may use the server, besides those on this Mac. `*` stands for all.
        public var origins: [String] = []
        /// Longest reasoning in tokens, for all requests; a request can ask for less. Nil sets no limit.
        public var mostReasoning: Int? = 32_768
        /// Reasons also where a request allows few tokens and does not mention reasoning. Otherwise the model answers such a request at once.
        public var reasonsInShortAnswers = false
        /// Keeps the reasoning short where a request does not say how much it wants.
        public var briefly = false
        /// How the next word is chosen where a request does not say. The defaults are the ones NVIDIA recommends.
        public var temperature = Sampling().temperature, topP = Sampling().topP
        /// Longest silence while an answer is being made, in seconds. A request that waits longer, for example behind others, gets signs of life, as many programs give up after a minute or two.
        public var patience = 10.0
        /// Gets a line for every request.
        public var log: (@Sendable (String) -> Void)?
        public init() {}
    }
    public static let version = "0.4.0"
    private let http: HTTPServer
    public init(_ backend: Backend, _ settings: Settings = Settings()) throws { let api = API(backend, settings); http = try HTTPServer(host: settings.host, port: settings.port, patience: settings.patience) { try await api.handle($0, $1) } }
    /// Starts to listen, and returns the port.
    public func start() async throws -> Int { Int(try await http.start()) }
    public func stop() { http.stop() }
}

/// Finds out what a request asks for.
struct API: Sendable {
    static let model = "dory2-4b"
    let backend: Backend, settings: DoryServer.Settings, started = Int(Date().timeIntervalSince1970), kept = KeptResponses()
    init(_ b: Backend, _ s: DoryServer.Settings) { backend = b; settings = s }

    /// `dory2-4b` uses the number of loops the server was started with, `dory2-4b-k1` to `dory2-4b-k4` that many.
    static let models = [model] + (1...4).map { "\(model)-k\($0)" }
    /// These and the names from `--alias`: a program with a fixed name may look it up in the list before it asks anything.
    var names: [String] { API.models + settings.aliases.filter { !API.models.contains($0.lowercased()) } }
    /// The number of loops a name stands for, if it says.
    func loops(_ name: String?) throws -> Int? {
        guard let given = name?.lowercased() else { return nil }; let n = given.hasSuffix(":latest") ? String(given.dropLast(7)) : given
        if let i = API.models.firstIndex(of: n) { return i == 0 ? nil : i }
        if n == Library.repository.lowercased() || settings.aliases.contains(where: { [given, n].contains($0.lowercased()) }) { return nil }
        throw APIError(.notFound, "there is no model '\(name!)' here, only \(names.joined(separator: ", "))", code: "model_not_found")
    }

    /// Some programs add `/v1` to an address that has it already, others leave it out where it belongs.
    static func path(_ given: String) -> String {
        var p = given.split(separator: "/").map(String.init); while p.count > 1, p[0] == "v1", ["v1", "api"].contains(p[1]) { p.removeFirst() }
        if let f = p.first, ["chat", "completions", "responses", "messages", "models"].contains(f) { p.insert("v1", at: 0) }; return "/" + p.joined(separator: "/")
    }
    static func cors(_ r: HTTPRequest) -> [String: String] { r.headers["origin"].map { ["Access-Control-Allow-Origin": $0, "Vary": "Origin"] } ?? [:] }
    /// Any web page can send requests to a server on this Mac. Only pages that are themselves from here may.
    func mayAsk(_ origin: String) -> Bool {
        if settings.origins.contains("*") || settings.origins.contains(origin) { return true }
        guard let u = URLComponents(string: origin), let scheme = u.scheme else { return false }
        if ["http", "https"].contains(scheme) { let h = u.host?.lowercased() ?? ""; return ["localhost", "127.0.0.1", "[::1]", "::1"].contains(h) || h.hasSuffix(".localhost") }
        return ["app", "file", "tauri", "vscode-webview", "vscode-file", "capacitor"].contains(scheme)                        // desktop programs built from web pages
    }

    func handle(_ r: HTTPRequest, _ out: Reply) async throws {
        let began = Date(); let path = API.path(r.path), kind: Dialect = path.hasPrefix("/v1/messages") ? .anthropic : path.hasPrefix("/api/") ? .ollama : .openAI
        do { try await route(r, out); settings.log?("\(r.method) \(r.path) \(String(format: "%.2f", Date().timeIntervalSince(began))) s") } catch let e where !(e is CancellationError) {
            let x = API.problem(e); settings.log?("\(r.method) \(r.path) \(x.status.rawValue): \(x.message)")
            guard e is APIError || e is DoryError else { throw e }           // the connection broke
            try await out.send(x.status, kind.body(x))
        }
    }
    static func problem(_ e: Error) -> APIError {
        switch e {
        case let e as APIError: return e
        case DoryError.tooLong: return APIError(.badRequest, e.localizedDescription, code: "context_length_exceeded")
        case DoryError.text(let s): return APIError(.badRequest, s)
        default: return APIError(.failed, e.localizedDescription)
        }
    }

    private func route(_ r: HTTPRequest, _ out: Reply) async throws {
        if let o = r.headers["origin"], !mayAsk(o) { throw APIError(.forbidden, "pages from \(o) may not use this server" + (o == "null" ? "" : "; to allow them, start it with: dory serve --allow-origin \(o)")) }
        if r.method == "OPTIONS" { return try await out.send(.noContent, "text/plain", Data(), ["Access-Control-Allow-Methods": "GET, POST, OPTIONS", "Access-Control-Allow-Headers": r.headers["access-control-request-headers"] ?? "*", "Access-Control-Max-Age": "600"]) }
        let path = API.path(r.path), get = r.method == "GET" || r.method == "HEAD"
        if path == "/health", get { return try await out.send(["status": "ok"]) }
        if let key = settings.key {
            let given = r.headers["authorization"].map { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : $0 } ?? r.headers["x-api-key"] ?? ""
            guard API.same(given, key) else { throw APIError(.unauthorized, "a wrong API key, or none", code: "invalid_api_key") }
        }
        func post() throws { if r.method != "POST" { throw APIError(.notAllowed, "\(path) takes POST, not \(r.method)") } }
        switch path {
        case "/", "/api": try await out.send(.ok, "text/plain; charset=utf-8", Data("dory2-metal is running\n".utf8), [:])
        case "/v1/models" where get: try await out.send(["object": "list", "data": .array(names.map(card))])
        case _ where path.hasPrefix("/v1/models/") && get:
            let name = String(path.dropFirst(11)); _ = try loops(name); try await out.send(card(name))
        case "/v1/chat/completions": try post(); try await chat(try r.json(), out)
        case "/v1/completions": try post(); try await complete(try r.json(), out)
        case "/v1/responses": try post(); try await responses(try r.json(), out)
        case _ where path.hasPrefix("/v1/responses/") && get:
            let id = String(path.dropFirst(14)); guard let x = await kept.get(id) else { throw APIError(.notFound, "there is no response \(id) here; the last \(KeptResponses.most) are kept") }; try await out.send(x.response)
        case "/v1/messages": try post(); try await messages(try r.json(), out)
        case "/v1/messages/count_tokens": try post(); try await countTokens(try r.json(), out)
        case "/api/chat": try post(); try await ollamaChat(try r.json(), out)
        case "/api/generate": try post(); try await ollamaGenerate(try r.json(), out)
        case "/api/tags" where get: try await out.send(ollamaTags)
        case "/api/ps" where get: try await out.send(ollamaRunning)
        case "/api/show": try post(); try await out.send(try ollamaShow(try r.json()))
        case "/api/version" where get: try await out.send(["version": .string(API.ollamaVersion)])
        case "/v1/embeddings", "/api/embed", "/api/embeddings": throw APIError(.notImplemented, "Dory2.0 writes text; it has no embeddings")
        case "/api/pull", "/api/push", "/api/create", "/api/copy", "/api/delete": throw APIError(.notImplemented, "this server has one model; manage it with the program `dory`")
        default: throw APIError(.notFound, "there is nothing at \(r.path)")
        }
    }
    /// What programs read from other servers to find out what a model can do, under the names that several of them use.
    private func card(_ id: String) -> JSON {
        let k = API.models.firstIndex(of: id) ?? 0, n = JSON(backend.context), kinds: JSON = ["modality": "text->text", "input_modalities": ["text"], "output_modalities": ["text"]]
        return ["id": .string(id), "object": "model", "created": JSON(started), "owned_by": "nvidia", "root": .string(Library.repository), "display_name": .string("Dory2.0-4B" + (k == 0 ? "" : k == 1 ? ", 1 loop" : ", \(k) loops")),
                "max_model_len": n, "context_length": n, "context_window": n, "capabilities": ["text", "chat", "tools", "reasoning"], "architecture": kinds, "supported_parameters": API.parameters]
    }
    static let parameters: JSON = ["max_tokens", "temperature", "top_p", "top_k", "min_p", "seed", "stop", "frequency_penalty", "presence_penalty", "repetition_penalty", "logit_bias",
                                   "tools", "tool_choice", "response_format", "structured_outputs", "reasoning"]
    /// Compares in the same time wherever the first difference is.
    private static func same(_ a: String, _ b: String) -> Bool { let x = Array(a.utf8), y = Array(b.utf8); return x.count == y.count && zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0 }

    // MARK: - what the APIs have in common

    enum Dialect {
        case openAI, anthropic, ollama
        func body(_ e: APIError) -> JSON {
            let type = switch e.status { case .unauthorized: "authentication_error"; case .notFound: "not_found_error"; case .forbidden: "permission_error"; case .failed: "api_error"; case .tooLarge: "request_too_large"; default: "invalid_request_error" }
            switch self {
            case .openAI: return ["error": ["message": .string(e.message), "type": .string(type), "param": nil, "code": JSON(e.code)]]
            case .anthropic: return ["type": "error", "error": ["type": .string(type), "message": .string(e.message)]]
            case .ollama: return ["error": .string(e.message)]
            }
        }
    }
    static func id(_ prefix: String) -> String { prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    /// Reads members of a request and complains about those of the wrong kind.
    struct Fields {
        let x: JSON; init(_ x: JSON) { self.x = x }
        private func get<T>(_ k: String, _ what: String, _ read: (JSON) -> T?) throws -> T? { guard let v = x.given(k) else { return nil }; guard let t = read(v) else { throw APIError(.badRequest, "'\(k)' must be \(what)") }; return t }
        func int(_ k: String, _ range: ClosedRange<Int>) throws -> Int? { try get(k, "a whole number from \(range.lowerBound)\(range.upperBound == .max ? " up" : " to \(range.upperBound)")") { v in v.int.flatMap { range.contains($0) ? $0 : nil } } }
        func double(_ k: String, _ range: ClosedRange<Double>) throws -> Double? { try get(k, "a number from \(range.lowerBound) to \(range.upperBound)") { v in v.double.flatMap { range.contains($0) ? $0 : nil } } }
        func bool(_ k: String) throws -> Bool? { try get(k, "true or false") { $0.bool } }
        func string(_ k: String) throws -> String? { try get(k, "a text") { $0.string } }
        func array(_ k: String) throws -> [JSON]? { try get(k, "a list") { $0.array } }
        /// A text or several
        func strings(_ k: String) throws -> [String]? { try get(k, "a text or a list of texts") { v in v.string.map { [$0] } ?? v.array.flatMap { a in let s = a.compactMap(\.string); return s.count == a.count ? s : nil } } }
    }

    /// The settings that the OpenAI forms share. `loops` and NVIDIA's own `vllm_xargs.num_loops` choose the number of loops for one request.
    func common(_ r: inout Assistant.Request, _ x: JSON) throws {
        let f = Fields(x); r.loops = try f.int("loops", 1...4) ?? (try x.given("vllm_xargs").flatMap { try Fields($0).int("num_loops", 1...4) }) ?? (try loops(try f.string("model")))
        var s = Sampling(); s.temperature = try f.double("temperature", 0...10) ?? settings.temperature; s.topP = try f.double("top_p", 0...1) ?? settings.topP
        s.topK = max(0, try f.int("top_k", -1...Int.max) ?? 0); s.minP = try f.double("min_p", 0...1) ?? 0
        s.presencePenalty = try f.double("presence_penalty", -2...2) ?? 0; s.frequencyPenalty = try f.double("frequency_penalty", -2...2) ?? 0; s.repeatPenalty = try f.double("repetition_penalty", 0.01...10) ?? 1
        for b in x.given("logit_bias")?.object ?? [] { guard let id = Int(b.key), let v = b.value.double, abs(v) <= 100 else { throw APIError(.badRequest, "'logit_bias' maps token numbers to values from -100 to 100") }; s.bias[id] = v }
        s.seed = try API.seed(f); r.sampling = s; r.stop = try f.strings("stop") ?? []; r.mostReasoning = settings.mostReasoning
        // Names for the same thing from Qwen, llama.cpp, OpenRouter and Anthropic
        for (from, name) in [(x, "thinking_budget"), (x, "thinking_budget_tokens"), (x["chat_template_kwargs"], "thinking_budget"), (x["reasoning"], "max_tokens"), (x["thinking"], "budget_tokens")] {
            if let from, let n = try Fields(from).int(name, -1...Int.max), n >= 0 { r.mostReasoning = min(n, r.mostReasoning ?? n) }
        }
    }
    static func seed(_ f: Fields) throws -> UInt64 { try f.int("seed", Int.min...Int.max).map { UInt64(truncatingIfNeeded: $0) & 0xFFFF_FFFF } ?? UInt64.random(in: 0...0xFFFF_FFFF) }

    /// Reasoning counts towards the limit. Where a request says nothing about it and leaves little room, as programs do that know only models without it, the model answers at once.
    func leaveOutReasoning(_ r: inout Assistant.Request, _ x: JSON) {
        func says(_ x: JSON?, _ names: [String]) -> Bool { names.contains { x?.given($0) != nil } }
        let asked = says(x, ["reasoning_effort", "thinking", "enable_thinking", "think", "thinking_budget", "thinking_budget_tokens"]) || says(x.given("reasoning"), ["effort", "enabled", "max_tokens", "summary"])
            || says(x.given("chat_template_kwargs"), ["enable_thinking", "medium_effort", "thinking_budget"])
        if !asked, !settings.reasonsInShortAnswers, (r.limit ?? .max) < Assistant.Request.roomToThink { r.think = false }
    }

    /// With `Settings.briefly`, a request that says nothing about how much to reason gets the short way. Where the model does not reason, its prompt stays as it is.
    func keepShort(_ r: inout Assistant.Request, _ x: JSON) {
        let howMuch = x.given("reasoning_effort") ?? x.given("reasoning")?.given("effort") ?? x.given("chat_template_kwargs")?.given("medium_effort") ?? x.given("output_config")?.given("effort")
        if settings.briefly, r.reasons, howMuch == nil, x.given("think")?.string == nil { r.briefly = true }
    }

    /// How much to think. NVIDIA trained two ways, a normal one and a shorter one, besides none at all.
    static func effort(_ r: inout Assistant.Request, _ level: String?) throws {
        switch level?.lowercased() {
        case nil, "medium", "high", "xhigh", "max": break
        case "none", "minimal": r.think = false
        case "low": r.briefly = true
        case let other?: throw APIError(.badRequest, "'\(other)' is no reasoning effort; there are none, minimal, low, medium, high, xhigh and max")
        }
    }
    static func function(_ f: JSON, parameters: String = "parameters") throws -> Tool {
        guard let n = f["name"]?.string, !n.isEmpty else { throw APIError(.badRequest, "a tool needs a name") }
        return Tool(name: n, description: f.given("description")?.string, parameters: f.given(parameters), more: f.object!.filter { !["type", "name", "description", parameters, "cache_control", "defer_loading"].contains($0.key) && $0.value != .null })
    }
    /// The text of a message, which comes whole or in parts.
    static func text(_ v: JSON?) throws -> String {
        guard let v, v != .null else { return "" }; if let s = v.string { return s }
        guard let parts = v.array else { throw APIError(.badRequest, "'content' must be a text or a list of parts") }
        return try parts.map { p in
            if let s = p.string { return s }; let type = p["type"]?.string ?? ""
            if ["text", "input_text", "output_text", "refusal", "summary_text", "reasoning_text"].contains(type), let s = (p["text"] ?? p["refusal"])?.string { return s }
            throw APIError(.badRequest, "Dory2.0 reads only text, not '\(type)'")
        }.joined()
    }

    /// Sends the first piece on only when the model has started, so that a request that cannot be answered still gets a proper error.
    struct Pieces: AsyncSequence, AsyncIteratorProtocol {
        typealias Element = Assistant.Output
        private var first: Assistant.Output?, rest: AsyncThrowingStream<Assistant.Output, Error>.Iterator
        init(_ first: Assistant.Output?, _ rest: AsyncThrowingStream<Assistant.Output, Error>.Iterator) { self.first = first; self.rest = rest }
        mutating func next() async throws -> Assistant.Output? { if let f = first { first = nil; return f }; let n = try await rest.next(); if n == nil { try Task.checkCancellation() }; return n }
        func makeAsyncIterator() -> Pieces { self }
    }
    static let events = "text/event-stream; charset=utf-8", idle = ": waiting\n\n"
    func start(_ r: Assistant.Request) async throws -> Pieces { var r = r; r.goesOn = true; var i = backend.respond(to: r).makeAsyncIterator(); let f = try await i.next(); if f == nil { try Task.checkCancellation() }; return Pieces(f, i) }

    /// Everything a model writes for a request, for answers that are sent as a whole. Blank lines are the signs of life here: JSON may start with them.
    struct Whole {
        var reasoning = "", text = "", calls: [ToolCall] = [], finish = Assistant.Finish.end, answer = Answer(), isDone = false
        /// The call that is being written, with the JSON text of its arguments so far. One that is still here at the end was cut off by the limit.
        var unfinished: (id: String, name: String, arguments: String)?
        mutating func add(_ p: Assistant.Output) {
            switch p {
            case .reasoning(let s): reasoning += s
            case .text(let s): text += s
            case .calling(let id, let name): unfinished = (id, name, "")
            case .arguments(let s): unfinished?.arguments += s
            case .call(let c): calls.append(c); unfinished = nil
            case .done(let f, let a): finish = f; answer = a; isDone = true
            }
        }
    }
    func whole(_ r: Assistant.Request, _ out: Reply) async throws -> Whole {
        out.stream("application/json", idle: "\n"); var w = Whole(); for try await p in try await start(r) { w.add(p) }
        guard w.isDone else { throw CancellationError() }; return w
    }
}
extension Answer {
    /// Tokens of the reasoning, `</think>` included.
    func reasoningTokens(_ r: Assistant.Request) -> Int { guard r.think, r.call == .free, case .conversation = r.input else { return 0 }; return tokens.firstIndex(of: 13).map { $0 + 1 } ?? tokens.count }
}

/// The last answers of the Responses API, to which later requests can refer.
actor KeptResponses {
    static let most = 200
    private var all: [String: (conversation: [Message], response: JSON)] = [:], order: [String] = []
    func get(_ id: String) -> (conversation: [Message], response: JSON)? { all[id] }
    func keep(_ id: String, _ c: [Message], _ r: JSON) { all[id] = (c, r); order.append(id); if order.count > KeptResponses.most { all[order.removeFirst()] = nil } }
}
