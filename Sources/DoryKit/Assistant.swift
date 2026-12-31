// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation
import os

/// The model together with its tokenizer, for use in an app. It works on a thread of its own, so the app stays responsive. Questions wait for each other.
///
///     let dory = try await Assistant(folder: folder)
///     for try await piece in dory.answer("Why is the sky blue?") { print(piece, terminator: "") }
public actor Assistant {
    private let queue = DispatchSerialQueue(label: "Dory", qos: .userInitiated), model: Dory, loops: Int
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    public nonisolated let tokenizer: Tokenizer
    /// Seconds it took to load the files.
    public nonisolated let loadSeconds: Double
    /// The weights that were loaded, 8-bit or 4-bit.
    public nonisolated let weights: Weights
    /// The most tokens that a question and its answer may have together. Every token needs memory: 61 KB with 4 loops, 24 KB with one.
    public nonisolated let context: Int
    /// Counts the requests, so that reading ahead can stop for a new one.
    private let requests = OSAllocatedUnfairLock(initialState: 0)
    /// Programs often ask several things in a row, so the model reads ahead only after so many seconds without a request.
    static let pause = 1.0
    /// The model can read 262,144 tokens.
    public static let largestContext = 262_144

    /// `folder` holds `dory2.safetensors` and `tokenizer.json`, as `Library.install` or `dory pull` leave them. `small` saves 1 to 3 GB of memory. With 2 to 4
    /// loops it is up to 12 % slower, and it only remembers the last conversation instead of four.
    public init(folder: URL, loops: Int = 4, context: Int = 65_536, small: Bool = false) async throws {
        precondition((1...4).contains(loops) && context > 0); let start = Date()
        async let words = Tokenizer(folder.appendingPathComponent("tokenizer.json"))            // both at the same time
        model = try Dory(model: folder.appendingPathComponent(ModelFile.name), loops: loops, quickDrafts: !small); weights = model.weights; if small { model.mostSnapshots = 2; model.mostParked = 0 }
        tokenizer = try await words; self.loops = loops; self.context = min(context, Assistant.largestContext); loadSeconds = Date().timeIntervalSince(start)
    }

    public struct Request: Sendable {
        public enum Input: Sendable { case conversation([Message]), text(String) }
        /// A conversation whose last message is to be answered, or a text to be continued as it is.
        public var input: Input
        /// Functions the model may ask for.
        public var tools: [Tool] = []
        /// Whether it has to.
        public var call = Prompt.Call.free
        /// The form the answer must have.
        public var format: AnswerFormat?
        /// Whether the model writes out its reasoning first, and whether it should keep that short.
        public var think = true, briefly = false
        /// Longest reasoning in tokens. The model sometimes goes round in circles instead of answering; at this point it is made to answer. Nil lets it go on.
        public var mostReasoning: Int?
        /// Longest answer in tokens, reasoning included. Without it, as long as `context` allows. Reasoning never uses up all of it: half of it, at most 1,024 tokens,
        /// is kept for the answer itself, and with a limit below 64 the model answers at once.
        public var limit: Int?
        /// 1 to 4. More loops take longer per word and are more accurate. Without it, the number given when loading.
        public var loops: Int?
        public var sampling = Sampling()
        /// The answer ends before any of these texts.
        public var stop: [String] = []
        /// Whether another question will probably follow. Then the model gets ready for it when nobody has asked anything for a second, and answers it sooner. A new
        /// question changes how the conversation since the last one is written down: the reasoning goes. So what came after it has to be read again, for example
        /// what tools returned. A request that comes in between does not have to wait for that.
        public var goesOn = false
        /// For comparison: false turns off guessing ahead.
        public var guess = true
        /// Reasoning that has to break off half-way does more harm than good. With a smaller limit than this, `think = false` gives better answers, unless they should be short.
        public static let roomToThink = 2048
        static let keptForAnswer = 1024, leastToThink = 64
        var thinks: Bool { think && mostReasoning != 0 && (limit ?? .max) >= Request.leastToThink }
        var isChat: Bool { if case .conversation = input { true } else { false } }
        /// Whether the answer starts with reasoning.
        public var reasons: Bool { isChat && thinks && call == .free }
        func reasoning(within limit: Int) -> Int { max(1, min(mostReasoning ?? .max, limit - min(limit / 2, Request.keptForAnswer))) }
        public init(_ conversation: [Message]) { input = .conversation(conversation) }
        public init(continuing text: String) { input = .text(text) }
    }
    /// Why an answer ended. `limit`: it reached `Request.limit` or the end of the context, perhaps in the middle of a call. `calls`: the model waits for the results of its calls, and all of them are whole.
    public enum Finish: Sendable, Equatable { case end, limit, stop(String), calls }
    /// What the model writes, piece by piece. A call is announced with `calling` as soon as its name is there. Then the JSON text of its arguments comes bit by bit in `arguments`, and at the
    /// end all of it in `call`, which is enough for a program that does not want to show the call while it is being written. Calls come one after the other.
    ///
    /// If the limit stops the model in the middle of a call, its `call` never comes and the JSON text stays unfinished. So half a call cannot be run by mistake. The answer then ends with `limit`,
    /// even if there are whole calls before this one.
    public enum Output: Sendable { case reasoning(String), text(String), calling(id: String, name: String), arguments(String), call(ToolCall), done(Finish, Answer) }

    /// Answers piece by piece. The last piece says why the answer ended and what it took. Stop reading, or cancel the task that reads, to stop the model.
    public nonisolated func respond(to request: Request) -> AsyncThrowingStream<Output, Error> {
        let number = requests.withLock { $0 += 1; return $0 }
        return AsyncThrowingStream { out in
            let work = Task {
                do { try await write(request, try prepare(request), out); out.finish() } catch is CancellationError { out.finish() } catch { out.finish(throwing: error) }
                getReady(after: number)
            }
            out.onTermination = { _ in work.cancel() }
        }
    }
    /// Reads ahead for the next questions, from a second after the request with this number until there is another one.
    private nonisolated func getReady(after number: Int) { Task { [weak self] in try? await Task.sleep(nanoseconds: UInt64(1e9 * Assistant.pause)); await self?.readAhead(after: number) } }
    private func readAhead(after number: Int) { try? model.readAhead { requests.withLock { $0 } == number } }
    /// The answer to a question, or to the last message of a conversation, without the reasoning.
    public nonisolated func answer(_ conversation: [Message], think: Bool = true, loops: Int? = nil) -> AsyncThrowingStream<String, Error> {
        var r = Request(conversation); r.think = think; r.loops = loops; let all = respond(to: r)
        return AsyncThrowingStream { out in
            let work = Task { do { for try await p in all { if case .text(let s) = p { out.yield(s) } }; out.finish() } catch { out.finish(throwing: error) } }
            out.onTermination = { _ in work.cancel() }
        }
    }
    public nonisolated func answer(_ question: String, think: Bool = true, loops: Int? = nil) -> AsyncThrowingStream<String, Error> { answer([Message(.user, question)], think: think, loops: loops) }

    /// The tokens the model reads for a request.
    public nonisolated func tokens(of r: Request) -> [Int] {
        switch r.input {
        case .conversation(let m): return tokenizer.encode(Prompt(m, tools: r.tools, think: r.thinks, briefly: r.briefly, call: r.call))
        case .text(let s): return [Assistant.textStart] + tokenizer.encode(s)
        }
    }
    static let textStart = 1
    static let enough = "\n\nI have thought about this for long enough, so I will answer now.\n"
    /// Ends the reasoning when it has taken long enough, unless the model has ended it by then, with `</think>` or by beginning a call: words put into a call could end up in a file. Whatever comes after the start of a call no
    /// longer counts as reasoning, even if the model goes on with it there, and ends at the limit for the whole answer at the latest. Without tools, the mark of a call is ordinary text and ends nothing.
    static func interruption(_ r: Request, within limit: Int, _ t: Tokenizer) -> Dory.Interruption? {
        r.reasons ? Dory.Interruption(after: r.reasoning(within: limit), unless: r.tools.isEmpty ? [OutputParser.thinkEnd] : [OutputParser.thinkEnd, OutputParser.callStart], tokens: t.encode(enough) + [OutputParser.thinkEnd]) : nil
    }

    /// How many tokens of the prompt the next one of the conversation starts with, too. The words that ask for short reasoning follow the last question only, and
    /// can share a token with its end. Nil: everything up to the answer stays.
    nonisolated func lasting(_ r: Request, _ prompt: [Int]) -> Int? {
        guard r.briefly else { return nil }; var next = r; next.briefly = false
        return zip(prompt, tokens(of: next)).prefix { $0 == $1 }.count
    }

    /// What the prompt starts with that comes after the answer `said`, up to the mark of the new question, the last token.
    nonisolated func next(_ r: Request, after said: String) -> [Int] {
        guard case .conversation(let talk) = r.input else { return [] }; var next = r; next.input = .conversation(talk + [Message(.assistant, said), Message(.user, "")])
        let all = tokens(of: next), starts = all.indices.filter { all[$0] == Dory.messageStart }; return Array(all[...starts[starts.count - 2]])
    }

    private struct Prepared { let prompt: [Int], lasting: Int?, guide: Guide? }
    /// Finds what is wrong with a request before it waits for its turn.
    private nonisolated func prepare(_ r: Request) throws -> Prepared {
        let prompt = tokens(of: r); guard prompt.count < context else { throw DoryError.tooLong(tokens: prompt.count, limit: context) }
        if let k = r.loops, !(1...4).contains(k) { throw DoryError.text("the number of loops must be from 1 to 4, not \(k)") }
        return Prepared(prompt: prompt, lasting: lasting(r, prompt), guide: try Guide(r.format, tokenizer, thinking: r.reasons, tools: r.isChat ? r.tools : [], call: r.isChat ? r.call : .free))
    }
    private func write(_ r: Request, _ ready: Prepared, _ out: AsyncThrowingStream<Output, Error>.Continuation) throws {
        try Task.checkCancellation(); let prompt = ready.prompt, guide = ready.guide, room = context - prompt.count, limit = max(1, min(r.limit ?? room, room)), chat = r.isChat, thinking = r.reasons
        var parser = OutputParser(tokenizer, thinking: thinking, tools: chat ? r.tools : [], call: chat ? r.call : .free), plain = tokenizer.stream(), stops = StopFinder(r.stop), found: String?, called = false, said = ""
        func say(_ s: String) { if !s.isEmpty { out.yield(.text(s)); said += s } }
        func send(_ pieces: [OutputParser.Piece]) {
            for p in pieces where found == nil {
                switch p {
                case .reasoning(let s): out.yield(.reasoning(s))
                case .calling(let id, let name): say(stops.rest()); out.yield(.calling(id: id, name: name))
                case .arguments(let s): out.yield(.arguments(s))
                case .call(let c): out.yield(.call(c)); called = true
                case .text(let t): let (s, stop) = stops.add(t); say(s); found = stop
                }
            }
        }
        var ended = false; let interruption = Assistant.interruption(r, within: limit, tokenizer)
        let a = try model.write(after: prompt, lasting: ready.lasting, limit: limit, loops: r.loops ?? loops, sampling: r.sampling, guide: guide, interruption: interruption, guess: r.guess, draft: nil, reuse: true) { token in
            if Dory.ends.contains(token) { ended = true; return false }
            if chat { send(parser.add(token)) } else { let s = plain.add(token); if !s.isEmpty { send([.text(s)]) } }
            return found == nil && !Task.isCancelled
        }
        try Task.checkCancellation()
        let cut = !ended && parser.isInCall                             // the limit struck in the middle of a call
        if chat { send(parser.end(cut: cut)) } else { let s = plain.rest(); if !s.isEmpty { send([.text(s)]) } }
        if found == nil { say(stops.rest()) }
        out.yield(.done(found.map { .stop($0) } ?? (cut ? .limit : called ? .calls : ended ? .end : .limit), a))
        // After a call come its results, and after an answer that was cut off perhaps the same prompt again
        if r.goesOn, chat, !called, ended || found != nil { out.finish(); let next = next(r, after: said); if next.count < context { model.expect(next) } }
    }
}

/// Looks for texts that end the answer. What could be the start of one is held back until it is clear.
struct StopFinder {
    private let stops: [String]; private var held = ""
    init(_ stops: [String]) { self.stops = stops.filter { !$0.isEmpty } }
    mutating func add(_ s: String) -> (String, found: String?) {
        guard !stops.isEmpty else { return (s, nil) }
        held += s
        if let (r, stop) = stops.compactMap({ s in held.range(of: s, options: .literal).map { ($0, s) } }).min(by: { $0.0.lowerBound < $1.0.lowerBound }) { let out = String(held[..<r.lowerBound]); held = ""; return (out, stop) }
        let u = Array(held.utf8); var keep = 0
        for s in stops { let t = Array(s.utf8); for n in stride(from: min(t.count - 1, u.count), to: keep, by: -1) where u.suffix(n).elementsEqual(t.prefix(n)) { keep = n; break } }
        let out = String(decoding: u.dropLast(keep), as: UTF8.self); held = String(decoding: u.suffix(keep), as: UTF8.self); return (out, nil)
    }
    mutating func rest() -> String { defer { held = "" }; return held }
}
