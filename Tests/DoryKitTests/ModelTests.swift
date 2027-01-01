// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import DoryKit

/// Tests with the real weights. They run where `dory pull` has installed the 8-bit model, one after another because of the memory.
@Suite(.serialized, .enabled(if: Library.installed(.bits8), "needs the model; see `dory pull`"))
struct ModelTests {
    static let folder = Library.folder(.bits8)
    static let words = try! Tokenizer(folder.appendingPathComponent("tokenizer.json"))
    static let model = try! Dory(model: folder.appendingPathComponent(ModelFile.name), loops: 2)
    static let dory = Loader()
    actor Loader { private var a: Assistant?; func get() async throws -> Assistant { if let a { return a }; let n = try await Assistant(folder: ModelTests.folder, loops: 2); a = n; return n } }
    var greedy: Sampling { var s = Sampling(); s.temperature = 0; return s }
    func prompt(_ q: String, think: Bool = false) -> [Int] { ModelTests.words.encode(Prompt([Message(.user, q)], think: think)) }

    @Test func readsTheSameInCallsOfAnySize() throws {
        let m = ModelTests.model, ids = Array(prompt("Tell me about the tides, the moon and the harbour of a small town in the north, and why ships wait for high water.").prefix(33)); var last: [[Float]] = []
        for n in [1, 3, 8] { try m.reset(loops: 2); var at = 0; while at < ids.count - 1 { let k = min(n, ids.count - 1 - at); _ = try m.read(Array(ids[at..<at + k])); m.keep(k); at += k }; last.append(Array(try m.read([ids[at]]))); m.keep(1) }
        for x in last.dropFirst() { #expect(x.indices.max { x[$0] < x[$1] } == last[0].indices.max { last[0][$0] < last[0][$1] }); #expect(zip(x, last[0]).map { abs($0 - $1) }.max()! < 0.75) }
    }
    /// Long prompts are read 128 tokens at a time, which has programs of its own. Afterwards the text goes on in small calls, also with guesses in between.
    @Test(arguments: [Weights.bits8, .bits4]) func readsTheSameInLongCalls(_ w: Weights) throws {
        guard Library.installed(w) else { return }
        let m = w == .bits8 ? ModelTests.model : try Dory(model: Library.folder(w).appendingPathComponent(ModelFile.name), loops: 2)
        let text = (1...12).map { "On day \($0) the harbour master wrote down \($0 * 7 % 11) ships, \($0 * 5 % 13) storms and the height of the tide. " }.joined(), ids = Array(ModelTests.words.encode(text).prefix(281)); #expect(ids.count == 281)
        for k in [1, 4] {
            var last: [[Float]] = []
            for long in [false, true] {
                try m.reset(loops: k); _ = try m.read(Array(ids[..<8]), sure: 1); m.keep(5)                                   // three wrong guesses, and four right ones to go through again
                if long { _ = try m.read([ids[7]], sure: 0, all: true); m.keep(0) }                                             // and a token that is only tried
                if long { _ = try m.read(text: Array(ids[5...])) } else { while m.seen < 281 { let n = min(m.seen < 256 ? 32 : 8, 281 - m.seen), at = m.seen; _ = try m.read(Array(ids[at..<at + n])); m.keep(n) } }
                #expect(m.seen == 281); last.append(Array(try m.read([ids[7]]))); m.keep(1)
            }
            #expect(last[0].indices.max { last[0][$0] < last[0][$1] } == last[1].indices.max { last[1][$0] < last[1][$1] }); #expect(zip(last[0], last[1]).map { abs($0 - $1) }.max()! < 0.5)
        }
    }
    @Test func loopsCountForOneAnswer() throws {
        let m = ModelTests.model, q = prompt("What is the capital of France?")
        for k in 1...4 { let a = try m.write(after: q, limit: 12, loops: k, sampling: greedy); #expect(a.loops == k); #expect(ModelTests.words.decode(a.tokens).contains("Paris")) }
        #expect(m.loops == 2 || (1...4).contains(m.loops))
    }
    @Test func guessingDoesNotChangeTheAnswer() throws {
        let m = ModelTests.model, q = prompt("Repeat this list three times: red, green, blue, yellow, black, white.")
        let slow = try m.write(after: q, limit: 90, loops: 3, sampling: greedy, guess: false, reuse: false), fast = try m.write(after: q, limit: 90, loops: 3, sampling: greedy, guess: true, reuse: false)
        #expect(ModelTests.words.decode(slow.tokens) == ModelTests.words.decode(fast.tokens)); #expect(fast.right.lookup + fast.right.draft > 0); #expect(slow.drafted == 0)
    }
    @Test func continuesFromWhatThePromptsShare() throws {
        let m = ModelTests.model, w = ModelTests.words, long = String(repeating: "The harbour office keeps the tide tables on the wall. ", count: 30)
        func ask(_ talk: [Message], reuse: Bool = true) throws -> Answer { try m.write(after: w.encode(Prompt(talk, think: false)), limit: 20, sampling: greedy, reuse: reuse) }
        func said(_ a: Answer) -> String { w.decode(a.tokens.filter { !Dory.ends.contains($0) }) }
        let system = Message(.system, long), first = [system, Message(.user, "Name one colour.")]; try m.reset(); let a = try ask(first); #expect(a.reused == 0)
        let second = first + [Message(.assistant, said(a)), Message(.user, "And another one. One word.")], b = try ask(second); #expect(b.reused > 300); #expect(b.promptTokens > b.reused)       // the conversation goes on
        let other = [system, Message(.user, "Name one animal.")], c = try ask(other); #expect(c.reused > 300)                          // another one starts the same
        let d = try ask(other); #expect(d.reused == d.promptTokens - 1); #expect(d.tokens == c.tokens)                                 // the same again
        #expect(said(b) == said(try ask(second, reuse: false))); #expect(said(c) == said(try ask(other, reuse: false)))                 // and none of it changed an answer
    }

    @Test func remembersSeveralConversations() throws {
        let m = ModelTests.model, w = ModelTests.words, long = String(repeating: "The harbour office keeps the tide tables on the wall. ", count: 60)
        func ask(_ talk: [Message], _ k: Int = 2, reuse: Bool = true) throws -> Answer { try m.write(after: w.encode(Prompt(talk, think: false)), limit: 16, loops: k, sampling: greedy, reuse: reuse) }
        func next(_ talk: [Message], _ a: Answer) -> [Message] { talk + [Message(.assistant, w.decode(a.tokens.filter { !Dory.ends.contains($0) })), Message(.user, "And another one? Answer briefly.")] }
        var x = [Message(.system, "You love boats. " + long), Message(.user, "Name one boat.")], y = [Message(.system, "You love birds. " + long), Message(.user, "Name one bird.")]
        let z = [x[0], Message(.user, "Name one sail." + long)]; try m.reset(); x = next(x, try ask(x)); y = next(y, try ask(y))
        #expect(try ask([Message(.user, "Write a title for this: " + long)], 1).loops == 1)                                             // with another number of loops in between
        let a = try ask(x); #expect(a.reused > 600); let b = try ask(y); #expect(b.reused > 600); let c = try ask(z); #expect(c.reused > 600)      // z starts like x
        let d = try ask(next(x, a)); #expect(d.reused > 600)                                                         // which goes on as if nothing had happened
        for (talk, got) in [(x, a), (y, b), (z, c), (next(x, a), d)] { #expect(w.decode(try ask(talk, reuse: false).tokens) == w.decode(got.tokens)) }
    }

    /// Agents often end every prompt with messages about the state of things, and replace them in the next one.
    @Test func goesOnWhenTheLastMessagesAreReplaced() throws {
        let m = ModelTests.model, w = ModelTests.words, long = String(repeating: "The harbour office keeps the tide tables on the wall. ", count: 60)
        func ask(_ talk: [Message], reuse: Bool = true) throws -> Answer { try m.write(after: w.encode(Prompt(talk, think: false)), limit: 24, sampling: greedy, reuse: reuse) }
        func notes(_ n: Int) -> [Message] { [Message(.user, "Note \(n) about the harbour: " + String(repeating: "the tide is at \(n) metres, ", count: 30)), Message(.user, "Note \(n) about the ships: " + String(repeating: "\(n) of them wait, ", count: 30))] }
        let other = [Message(.system, "You love birds. " + long), Message(.user, "Name one bird.")]; try m.reset(); _ = try ask(other)
        var talk = [Message(.system, "You love boats. " + long), Message(.user, "Tell me about boats. " + long)], a = try ask(talk + notes(0)), before = 0
        for n in 1...6 {
            before = w.encode(Prompt(talk, think: false)).count
            talk += [Message(.assistant, w.decode(a.tokens.filter { !Dory.ends.contains($0) })), Message(.user, "Go on, number \(n).")]; a = try ask(talk + notes(n))
            #expect(a.reused >= before - 8, "round \(n) read \(a.promptTokens - a.reused) tokens again"); #expect(a.reused < a.promptTokens - 300)
        }
        #expect(try ask(other).reused > 600)                                                                                              // no round took the place of another conversation
        for n in 1...5 { _ = try ask([Message(.system, "Give this text a title, number \(n)."), Message(.user, "The harbour office keeps \(n) tide tables on the wall, and the ships wait for high water before they leave. " + String(repeating: "They wait. ", count: 20))]) }
        let last = try ask(talk + notes(7)); #expect(last.reused >= before)                                                              // nor do short questions in between
        #expect(w.decode(last.tokens) == w.decode(try ask(talk + notes(7), reuse: false).tokens))
    }

    /// How many tokens two prompts start with in common.
    func shared(_ a: [Int], _ b: [Int]) -> Int { zip(a, b).prefix { $0 == $1 }.count }
    func brief(_ talk: [Message], think: Bool = true) -> Assistant.Request { var r = Assistant.Request(talk); r.briefly = true; r.think = think; r.sampling = greedy; r.limit = 64; return r }

    /// The words that ask for short reasoning follow the last question only, and can share a token with its end.
    @Test(arguments: [true, false]) func knowsWhatStaysOfAQuestionWithShortReasoning(_ think: Bool) async throws {
        let dory = try await ModelTests.dory.get()
        for end in ["", "one colour", "one colour.", "(the) \"best\"?\"", "one colour:\n", "one colour:\n\n", "one colour ", "x = {", "```\nx\n```", "a\r\n", "7", "色", "🙂"] {
            let talk = [Message(.system, "Be kind."), Message(.user, "Hello!"), Message(.assistant, "Hi."), Message(.user, end)], now = dory.tokens(of: brief(talk, think: think)), stays = try #require(dory.lasting(brief(talk, think: think), now))
            #expect(stays == shared(now, dory.tokens(of: brief(talk + [Message(.assistant, "Red."), Message(.user, "And another one.")], think: think))), "after \(end.debugDescription)"); #expect(now.count - stays < 24)
        }
        var usual = brief([Message(.user, "Hello!")]); usual.briefly = false; #expect(dory.lasting(usual, dory.tokens(of: usual)) == nil)
    }
    /// So the next prompt goes on from the end of that question, also where only two states are kept.
    @Test(arguments: [8, 2]) func goesOnAfterShortReasoning(_ states: Int) async throws {
        let dory = try await ModelTests.dory.get(), m = ModelTests.model, usual = m.mostSnapshots, long = "In \(states) harbours: " + String(repeating: "The harbour office keeps the tide tables on the wall. ", count: 12); m.mostSnapshots = states; defer { m.mostSnapshots = usual }
        func ask(_ talk: [Message], reuse: Bool = true) throws -> (prompt: [Int], answer: Answer) { let r = brief(talk), p = dory.tokens(of: r); return (p, try m.write(after: p, lasting: dory.lasting(r, p), limit: 12, loops: 1, sampling: greedy, guide: nil, reuse: reuse)) }
        let red = Message(.assistant, "Red."), first = [Message(.user, long + "Name one colour.")], second = first + [red, Message(.user, long + "And another one.")], third = second + [red, Message(.user, "And a third one?")]
        try m.reset(); let a = try ask(first), b = try ask(second), c = try ask(third); #expect(a.answer.reused < 10)
        #expect(b.answer.reused == shared(a.prompt, b.prompt)); #expect(b.answer.reused > a.prompt.count - 24); #expect(c.answer.reused == shared(b.prompt, c.prompt)); #expect(c.answer.reused > b.prompt.count - 24)
        // A prompt with a call after the question, read in one go. The next one adds another call. Then comes another conversation, and after that a new question: the text goes on from the first question.
        func call(_ city: String) -> [Message] { [Message(.assistant, "", calls: [ToolCall(name: "get_weather", arguments: ["city": .string(city)])]), Message(.tool, "Snow in \(city). " + long + long)] }
        let oslo = [Message(.user, long + "Is it colder in Oslo or in Rome?")] + call("Oslo"), rome = oslo + call("Rome"), why = rome + [Message(.assistant, "In Oslo."), Message(.user, "Why?")]
        try m.reset(); let d = try ask(oslo), e = try ask(rome); _ = try ask([Message(.user, "Give this a title: " + long)]); let f = try ask(why); #expect(e.answer.reused == d.prompt.count - 1); #expect(shared(d.prompt, f.prompt) > 100)
        if states == 8 { #expect(f.answer.reused == shared(d.prompt, f.prompt)) }                                                          // two states are too few for this
        for (talk, got) in [(second, b), (third, c)] { #expect(try ask(talk, reuse: false).answer.tokens == got.answer.tokens) }          // and none of it changed an answer
    }
    @Test func answersTheNextQuestionWithoutReadingTheLastOneAgain() async throws {
        let dory = try await ModelTests.dory.get(), first = brief([Message(.user, String(repeating: "The harbour office keeps the tide tables on the wall. ", count: 20) + "Name one colour.")]), a = try await all(first); #expect(!a.text.isEmpty)
        guard case .conversation(let talk) = first.input else { return }; let next = brief(talk + [Message(.assistant, a.text), Message(.user, "And another one.")]), b = try await all(next)
        #expect(b.answer.reused == shared(dory.tokens(of: first), dory.tokens(of: next))); #expect(b.answer.reused > 200)
    }

    // MARK: reading ahead for the next question

    /// What an agent sends after two calls. `why`: with the reasoning before them. No two topics share a text.
    func agent(_ topic: String, _ lines: Int = 14, why: Bool = false, briefly: Bool = true) -> Assistant.Request {
        let long = String(repeating: "The \(topic) office keeps its tables on the wall. ", count: lines)
        func call(_ city: String) -> [Message] { [Message(.assistant, "", reasoning: why ? "I should look at \(city)." : nil, calls: [ToolCall(name: "get_weather", arguments: ["city": .string(city)])]), Message(.tool, "Snow in \(city). " + long)] }
        var r = brief([Message(.system, "You know all about the \(topic)."), Message(.user, long + "Is it colder in Oslo or in Rome?")] + call("Oslo") + call("Rome")); r.briefly = briefly; return r
    }
    /// Asks the engine directly, with one loop, and returns the prompt, too.
    func direct(_ r: Assistant.Request, reuse: Bool = true, by m: Dory = ModelTests.model) async throws -> (prompt: [Int], answer: Answer) {
        let dory = try await ModelTests.dory.get(), p = dory.tokens(of: r); return (p, try m.write(after: p, lasting: dory.lasting(r, p), limit: 12, loops: 1, sampling: greedy, guide: nil, reuse: reuse))
    }
    func after(_ r: Assistant.Request, _ said: String, _ q: String = "Why?") -> Assistant.Request { guard case .conversation(let talk) = r.input else { return r }; var n = r; n.input = .conversation(talk + [Message(.assistant, said), Message(.user, q)]); return n }
    /// How many conversations the engine keeps besides the current one
    var kept: Int { kept(by: ModelTests.model) }
    func kept(by m: Dory) -> Int { (Mirror(reflecting: m).children.first { $0.label == "parked" }!.value as! [Any]).count }

    /// With short reasoning, and with normal reasoning that the program sends back, everything after the last question takes another form when there is a new one.
    @Test(arguments: [true, false]) func readsAheadWhatTheNextQuestionChanges(_ briefly: Bool) async throws {
        let dory = try await ModelTests.dory.get(), m = ModelTests.model, said = "In Oslo, and by a lot.", talk = agent(briefly ? "ferry" : "tram", why: !briefly, briefly: briefly), then = after(talk, said)
        try m.reset(); let a = try await direct(talk), ahead = dory.next(talk, after: said), p = dory.tokens(of: then), known = shared(a.prompt, p)
        #expect(shared(ahead, p) == ahead.count); #expect(p.count - ahead.count < 24); #expect(ahead.count - known > 300)
        m.expect(ahead); try m.readAhead { true }; let others = kept, b = try await direct(then); #expect(b.answer.reused == ahead.count - 1); #expect(kept == others)
        #expect(try await direct(after(talk, said, "When?")).answer.reused == ahead.count - 1)                                               // another question in its place
        #expect(try await direct(then, reuse: false).answer.tokens == b.answer.tokens)
        // Without it, as much has to be read as before
        try m.reset(); _ = try await direct(talk); let c = try await direct(then); #expect(c.answer.reused <= known); #expect(c.answer.tokens == b.answer.tokens)
    }
    @Test func readingAheadStopsForARequestAndGoesOnLater() async throws {
        let dory = try await ModelTests.dory.get(), m = ModelTests.model, said = "In Oslo, and by a lot.", talk = agent("canal"), then = after(talk, said), ahead = dory.next(talk, after: said)
        for (calls, later) in [(2, false), (4, false), (4, true)] {                                              // stopped before the first step, or after two of them
            try m.reset(); let known = shared(try await direct(talk).prompt, ahead), others = kept; var asked = 0; m.expect(ahead); try m.readAhead { asked += 1; return asked < calls }; #expect(asked == calls)
            if later { try m.readAhead { true } }
            let b = try await direct(then); #expect(later ? b.answer.reused == ahead.count - 1 : calls == 2 ? b.answer.reused == known : b.answer.reused > known + 100 && b.answer.reused < ahead.count - 100); #expect(kept == others)
            try m.readAhead { true }; #expect(try await direct(then).answer.reused == dory.lasting(then, b.prompt))                          // the question has come, so nothing is left to do
            if calls == 4 { #expect(try await direct(then, reuse: false).answer.tokens == b.answer.tokens) }
        }
    }
    /// Many programs ask for a title or for tags after an answer. That must not end the reading for the conversation itself, also when it had begun and little of the text is
    /// there. The answer is short here. There is one conversation too many, so the shortest has to go, which is the third. This needs a new engine: `reset` keeps the
    /// conversations of other tests, and the longer ones of them would stay instead of these.
    @Test func readsAheadAfterAnotherConversation() async throws {
        let dory = try await ModelTests.dory.get(), m = try Dory(model: ModelTests.folder.appendingPathComponent(ModelFile.name), loops: 1), talk = agent("glacier"), then = after(talk, "Oslo."), ahead = dory.next(talk, after: "Oslo."), others = [("title", 14), ("tag", 14), ("summary", 8), ("news", 14)].map { agent("\($0) of the glacier", $1) }
        for o in others.dropLast() { _ = try await direct(o, by: m) }; _ = try await direct(talk, by: m); m.expect(ahead); var asked = 0; try m.readAhead { asked += 1; return asked < 3 }; _ = try await direct(others[3], by: m); try m.readAhead { true }
        #expect(dory.tokens(of: others[2]).count < ahead.count - 50); #expect(try await direct(then, by: m).answer.reused == ahead.count - 1); #expect(kept(by: m) == 3)
        for i in [0, 1, 3] { let p = dory.tokens(of: others[i]); #expect(try await direct(others[i], by: m).answer.reused == p.count - 1) }
    }
    @Test func readsNothingAheadThatNobodyNeeds() async throws {
        let dory = try await ModelTests.dory.get(), m = ModelTests.model, talk = agent("valley"), then = after(talk, "In Oslo, and by a lot."), small = brief([Message(.user, "Name one colour of the valley.")])
        // The next question is there before anything was read. As the model gave another answer than the one here, the question gets a place of its own. The old one stays, too:
        // there is room for more places than the tests before can have filled.
        let places = m.mostParked; m.mostParked = 9; defer { m.mostParked = places }; try m.reset(); _ = try await direct(talk); m.expect(dory.next(talk, after: "In Oslo, and by a lot.")); let a = try await direct(then), again = dory.lasting(then, a.prompt); #expect(try await direct(then).answer.reused == again); var asked = 0; try m.readAhead { asked += 1; return true }; #expect(asked == 2); #expect(try await direct(then).answer.reused == again)
        // So little that nobody would notice
        _ = try await direct(small); asked = 0; m.expect(dory.next(small, after: "Green.")); try m.readAhead { asked += 1; return true }; #expect(asked == 1)
    }
    @Test func readingAheadPushesNobodyOut() async throws {
        let dory = try await ModelTests.dory.get(), m = ModelTests.model, room = m.parkedBytes, talk = agent("meadow"), other = agent("river"); defer { m.parkedBytes = room }
        try m.reset(); _ = try await direct(talk); m.expect(dory.next(talk, after: "In Oslo, and by a lot.")); let p = try await direct(other).prompt
        m.parkedBytes = 1; try m.readAhead { true }; #expect(try await direct(other).answer.reused == p.count - 1)                       // no room to set it aside
    }
    /// The whole way, with the answer that the model really gives. `goesOn` decides, and an answer that was cut off may be asked for again.
    @Test(arguments: ["goes on", "stopped", "ends", "cut off"]) func getsReadyWhenNobodyAsks(_ how: String) async throws {
        let dory = try await ModelTests.dory.get(); var talk = agent("orchard that \(how)"); talk.think = how == "goes on"; talk.loops = 1; talk.limit = how == "cut off" ? 3 : 600; talk.goesOn = how != "ends"; if how == "stopped" { talk.stop = [" "] }
        let a = try await all(talk); talk.limit = 8; #expect(a.finish == (how == "cut off" ? .limit : how == "stopped" ? .stop(" ") : .end)); try await Task.sleep(nanoseconds: UInt64(1.3e9 * Assistant.pause)); await dory.settled()
        let then = after(talk, a.text), ahead = dory.next(talk, after: a.text), b = try await all(then); #expect(["goes on", "stopped"].contains(how) ? b.answer.reused == ahead.count - 1 : b.answer.reused == dory.lasting(talk, dory.tokens(of: talk)))
    }
    @Test func aRequestInterruptsReadingAhead() async throws {
        let dory = try await ModelTests.dory.get(); var talk = agent("quarry", 60); talk.think = false; talk.loops = 1; talk.limit = 600; talk.goesOn = true; let a = try await all(talk); talk.limit = 8; #expect(a.finish == .end)
        var again = talk; again.goesOn = true; again.limit = 600; try await Task.sleep(nanoseconds: UInt64(0.3e9 * Assistant.pause)); #expect(try await all(again).answer.reused == dory.tokens(of: talk).count - 1)          // within the second
        try await Task.sleep(nanoseconds: UInt64(1.05e9 * Assistant.pause)); var title = ask("Name one colour of the quarry."); title.limit = 8; _ = try await all(title)
        let b = try await all(after(talk, a.text)); #expect(b.answer.reused >= dory.lasting(talk, dory.tokens(of: talk))!); #expect(b.answer.reused < dory.next(talk, after: a.text).count - 1)
    }

    /// `cut`: the JSON text of a call that the limit cut off.
    func all(_ r: Assistant.Request) async throws -> (reasoning: String, text: String, calls: [ToolCall], cut: String?, finish: Assistant.Finish, answer: Answer) {
        var x = (reasoning: "", text: "", calls: [ToolCall](), cut: String?.none, finish: Assistant.Finish.end, answer: Answer()), names: [String] = [], json: [String] = []       // calls as they are written
        for try await p in try await ModelTests.dory.get().respond(to: r) { switch p { case .reasoning(let s): x.reasoning += s; case .text(let s): x.text += s; case .calling(_, let name): #expect(json.count == x.calls.count); json.append(""); names.append(name); case .arguments(let s): json[json.count - 1] += s; case .call(let c): x.calls.append(c); case .done(let f, let a): x.finish = f; x.answer = a } }
        if json.count > x.calls.count { x.cut = json.removeLast(); names.removeLast(); #expect(x.finish == .limit); #expect(throws: JSON.Mistake.self) { try JSON(parsing: x.cut!) } }
        #expect(names == x.calls.map(\.name) && json == x.calls.map(\.arguments.compact)); return x
    }
    func ask(_ q: String, think: Bool = false) -> Assistant.Request { var r = Assistant.Request([Message(.user, q)]); r.think = think; r.sampling = greedy; r.limit = 1500; return r }
    static let weather = Tool(name: "get_weather", description: "Current weather in a city", parameters: ["type": "object", "properties": ["city": ["type": "string"], "days": ["type": "integer"]], "required": ["city"]])
    static let clock = Tool(name: "get_time", description: "Current time in a city", parameters: ["type": "object", "properties": ["city": ["type": "string"]], "required": ["city"]])
    static let write = Tool(name: "write", description: "Writes a file", parameters: ["type": "object", "properties": ["path": ["type": "string"], "content": ["type": "string"]], "required": ["path", "content"]])

    @Test func separatesReasoningFromTheAnswer() async throws { let x = try await all(ask("What is 17 times 23?", think: true)); #expect(!x.reasoning.isEmpty); #expect(x.text.contains("391")); #expect(!x.text.contains("</think>")); #expect(x.finish == .end) }
    @Test(arguments: [1, 4]) func answersWhenItHasThoughtForLongEnough(_ k: Int) async throws {
        var r = ask("What is 17 times 23?", think: true); r.loops = k; r.mostReasoning = 30; let x = try await all(r), n = ModelTests.words.encode(x.reasoning).count
        #expect(n > 30 && n < 60); #expect(x.reasoning.contains("long enough")); #expect(!x.text.isEmpty); #expect(!x.text.contains("think>")); #expect(x.finish == .end)
        r.mostReasoning = 0; #expect(try await all(r).reasoning.isEmpty); r.mostReasoning = 100_000; #expect(try await !all(r).reasoning.contains("long enough"))
    }
    @Test(arguments: [12, 63, 64, 400]) func alwaysHasRoomForTheAnswer(_ limit: Int) async throws {           // a program that asks for a title in 12 tokens wants a title
        var r = ask("Invent a title of two words for a story in which a lighthouse keeper finds a map. Consider at least ten ideas and compare them all before you choose.", think: true); r.limit = limit; let x = try await all(r)
        #expect(!x.text.isEmpty); #expect(x.reasoning.isEmpty == (limit < 64)); #expect(ModelTests.words.encode(x.reasoning).count < limit / 2 + 30); #expect(x.answer.tokens.count <= limit)
    }
    @Test func callsATool() async throws {
        var r = ask("What is the weather in Oslo for the next 3 days?", think: true); r.tools = [ModelTests.weather, ModelTests.clock]; let x = try await all(r)
        #expect(x.finish == .calls); #expect(x.calls.first?.name == "get_weather"); #expect(x.calls.first?.arguments["city"]?.string?.contains("Oslo") == true); #expect(x.calls.first?.arguments["days"]?.int == 3)
        r = Assistant.Request([Message(.user, "What is the weather in Oslo?"), Message(.assistant, "", calls: x.calls), Message(.tool, #"{"temperature_c": -7, "sky": "snow"}"#)]); r.tools = [ModelTests.weather]; r.sampling = greedy; r.limit = 1500; let y = try await all(r); #expect(y.text.contains("7")); #expect(y.finish == .end)
    }
    @Test func callsTheToolItIsToldTo() async throws {
        var r = ask("Hello! How are you?"); r.tools = [ModelTests.weather, ModelTests.clock]; r.call = .function("get_time"); r.limit = 200; let x = try await all(r); #expect(x.calls.first?.name == "get_time"); #expect(x.text.isEmpty)
        r.call = .some; let y = try await all(r); #expect(y.calls.count >= 1); #expect(y.text.isEmpty)
    }
    static let table = "NAMES = [\n    (\"one\", \"eins\"),\n    (\"two\", \"zwei\"),\n    (\"three\", \"drei\"),\n]\n"
    /// A list of objects, with texts full of quotes
    @Test(arguments: [1, 4]) func callsWithAListOfObjects(_ k: Int) async throws {
        var r = ask("names.py:\n\(ModelTests.table)\nReplace \"zwei\" by \"deux\" and \"drei\" by \"trois\", with one call of `edit` and two edits."); r.tools = [GuideTests.edit]; r.call = .some; r.limit = 400; r.loops = k
        for seed in 0..<3 {
            r.sampling = seed == 0 ? greedy : Sampling(seed: UInt64(seed)); let c = try #require(try await all(r).calls.first), edits = try #require(c.arguments["edits"]?.array, "\(c.arguments.compact)")
            #expect(c.name == "edit" && c.arguments["path"]?.string != nil && c.arguments.object?.count == 2); #expect(!edits.isEmpty)
            for e in edits { #expect(e.object?.map(\.key) == ["oldText", "newText"]); #expect(ModelTests.table.contains(e["oldText"]?.string ?? "?"), "\(e.compact)"); #expect((e["oldText"]?.string?.count ?? 0) > 2, "\(e.compact)") }
        }
    }
    /// The model forgets the backslash before the first quote in this file. The word after it shows that, whether it was guessed or not.
    @Test(arguments: [(1, 0), (2, 0), (2, 4)]) func guessingDoesNotChangeACall(_ k: Int, _ seed: UInt64) throws {
        let m = ModelTests.model, w = ModelTests.words, tools = [GuideTests.edit], g = try Guide(nil, w, thinking: false, tools: tools, call: .some)
        let q = w.encode(Prompt([Message(.user, "pairs.py:\nPAIRS = [\n    (\"one\", 1),\n    (\"two\", 2),\n    (\"three\", 3),\n]\n\nReplace \"one\" by \"ONE\" and \"three\" by \"THREE\", with one call of `edit`.")], tools: tools, think: false, call: .some))
        let s = seed == 0 ? greedy : Sampling(seed: seed), slow = try m.write(after: q, limit: 120, loops: k, sampling: s, guide: g, guess: false), fast = try m.write(after: q, limit: 120, loops: k, sampling: s, guide: g), text = w.decode(slow.tokens)
        #expect(text == w.decode(fast.tokens)); #expect(text.contains(#"(\"one\", 1)"#) && text.contains(#"(\"THREE\", 3)"#), "\(text)")
    }
    /// The model forgot the quote that ends the last text, so the end of the call has become part of it. If it could not stop there, it would write until it reaches the limit.
    @Test(arguments: [1, 4]) func aCallCanEndInAText(_ k: Int) throws {
        let m = ModelTests.model, w = ModelTests.words, tools = [GuideTests.edit], call = Prompt.Call.function("edit"); var g = try #require(try Guide(nil, w, thinking: false, tools: tools, call: call))
        let q = w.encode(Prompt([Message(.user, "names.py:\n\(ModelTests.table)\nReplace \"zwei\" by \"deux\", with one call of `edit`.")], tools: tools, think: false, call: call))
        let begun = w.encode("<parameter=path>\nnames.py\n</parameter>\n<parameter=edits>\n" + #"[{"oldText": "zwei", "newText": "deux}]\n</parameter>\n</function>\n"#, marks: false); for t in begun { #expect(g.allows(t)); g.wrote(t) }
        for seed in 0..<3 { let a = try m.write(after: q + begun, limit: 60, loops: k, sampling: seed == 0 ? greedy : Sampling(seed: UInt64(seed)), guide: g); #expect(a.tokens.count < 60, "\(w.decode(a.tokens))") }
    }
    /// At a temperature at which it writes nonsense, and with words that were guessed ahead
    @Test(arguments: [1, 4]) func keepsToTheToolWhateverItWrites(_ k: Int) throws {
        let m = ModelTests.model, w = ModelTests.words, tools = [GuideTests.edit, GuideTests.run]
        for (call, guess) in [(Prompt.Call.function("edit"), true), (.function("edit"), false), (.some, true)] {
            let q = w.encode(Prompt([Message(.user, "Repeat with your tools: \(ModelTests.table)")], tools: tools, think: false, call: call)); var g = try #require(try Guide(nil, w, thinking: false, tools: tools, call: call))
            let a = try m.write(after: q, limit: 60, loops: k, sampling: Sampling(temperature: 2.5, topP: 1, seed: 7), guide: g, guess: guess); for t in a.tokens { #expect(g.allows(t) || g.doubts(t) || g.endsEarly(t) && g.bracket == nil, "\(w.decode(a.tokens))"); g.wrote(t) }
        }
    }
    @Test func followsASchema() async throws {
        let schema: JSON = ["type": "object", "properties": ["name": ["type": "string"], "population_millions": ["type": "number"], "continent": ["enum": ["Europe", "Asia", "Africa"]], "cities": ["type": "array", "items": ["type": "string"], "minItems": 2, "maxItems": 3]], "required": ["name", "population_millions", "continent", "cities"], "additionalProperties": false]
        for think in [false, true] {
            var r = ask("Describe France.", think: think); r.format = .schema(schema); let x = try await all(r), v = try JSON(parsing: x.text)
            #expect(v["name"]?.string?.contains("France") == true); #expect(v["continent"] == "Europe"); #expect(v["population_millions"]?.double != nil); #expect((2...3).contains(v["cities"]?.array?.count ?? 0)); #expect(v.object?.count == 4); #expect(x.reasoning.isEmpty == !think)
            let t = x.answer.tokens; #expect(ModelTests.words.decode(Array(t[((t.lastIndex(of: OutputParser.thinkEnd) ?? -1) + 1)...])).hasPrefix("{"))                       // no blanks before it, although it would rather begin with a sentence
        }
        var r = ask("Give me the RGB values of orange as JSON."); r.format = .json; #expect(try JSON(parsing: try await all(r).text).object != nil)
        r = ask("Write a poem about snow, in plain text, without any JSON."); r.format = .schema(schema); r.sampling.temperature = 1.5; r.sampling.seed = 3; #expect((try JSON(parsing: try await all(r).text))["cities"] != nil)          // also against the model's will
    }
    /// With a tool and a format, the model decides by itself. The weather needs the tool, and nobody may make it up. What the tool says comes back in JSON, and so does the answer to a question that needs no tool.
    @Test(arguments: [false, true]) func callsAToolOrFollowsASchema(_ think: Bool) async throws {
        func form(_ name: String, _ type: String) -> AnswerFormat { .schema(["type": "object", "properties": .object([.init(name, ["type": .string(type)])]), "required": [.string(name)], "additionalProperties": false]) }
        var r = ask("What is the weather in Oslo right now?", think: think); r.tools = [ModelTests.weather]; r.format = form("temperature_celsius", "number"); let x = try await all(r)
        #expect(x.finish == .calls); #expect(x.text.isEmpty); #expect(x.calls.first?.arguments["city"]?.string?.contains("Oslo") == true)
        r.input = .conversation([Message(.user, "What is the weather in Oslo right now?"), Message(.assistant, "", calls: x.calls), Message(.tool, #"{"temperature_c": -7, "sky": "snow"}"#)]); let y = try await all(r); #expect(y.calls.isEmpty); #expect(try JSON(parsing: y.text)["temperature_celsius"]?.double == -7)
        r.input = .conversation([Message(.user, "What is the capital of France?")]); r.format = form("capital", "string"); let z = try await all(r); #expect(z.calls.isEmpty); #expect(try JSON(parsing: z.text)["capital"] == "Paris")
    }
    /// 20 kinds of teams with 20 kinds of leads each: that is too much, and it shows after the first brackets. The answer ends with an error then, not with JSON that looks right, and the next one is not affected.
    @Test func anAnswerThatCannotBeFollowedIsAnError() async throws {
        func kinds(_ n: Int, _ what: String, _ first: JSON) -> JSON { ["anyOf": .array((0..<n).map { i -> JSON in ["type": "object", "properties": ["name": first, "kind": ["const": .string("\(what) \(i)")]], "required": ["name", "kind"], "additionalProperties": false] })] }
        var r = ask("Invent a team."); r.format = .schema(kinds(20, "team", kinds(20, "lead", ["type": "string"]))); r.mostReasoning = 20
        for think in [false, true] {
            r.think = think; var text = ""; await #expect(throws: DoryError.self) { for try await p in try await ModelTests.dory.get().respond(to: r) { if case .text(let s) = p { text += s.filter { !$0.isWhitespace } } } }
            #expect(text.hasPrefix("{\"name\":{") && text.count < 11, "\(text)")
        }
        r.think = false; r.format = .schema(kinds(20, "team", ["type": "string"])); let x = try JSON(parsing: try await all(r).text); #expect(x["kind"]?.string?.hasPrefix("team ") == true && x.object?.count == 2)
    }
    @Test func stopsAtATextAndAtTheLimit() async throws {
        var r = ask("Count from 1 to 20, separated by commas."); r.stop = ["7"]; let x = try await all(r); #expect(x.finish == .stop("7")); #expect(x.text.contains("6")); #expect(!x.text.contains("7"))
        r.stop = []; r.limit = 5; let y = try await all(r); #expect(y.finish == .limit); #expect(y.answer.tokens.count == 5)
        r.limit = nil; r.input = .conversation([Message(.user, String(repeating: "word ", count: 70_000))]); await #expect(throws: DoryError.self) { try await all(r) }
    }
    /// A program can allow too few tokens for a long call. What there is of it then is no call, or half a file would be written.
    @Test func doesNotCallWhatTheLimitCutOff() async throws {
        var r = ask("Write the numbers from 1 to 50 to numbers.txt, one per line."); r.tools = [ModelTests.write]
        let whole = try await all(r), json = try #require(whole.calls.first?.arguments.compact); #expect(whole.finish == .calls && whole.cut == nil); #expect(whole.calls[0].arguments["content"]?.string?.contains("50") == true)
        r.limit = whole.answer.tokens.count / 2; let half = try await all(r), cut = try #require(half.cut); #expect(half.finish == .limit && half.calls.isEmpty); #expect(cut.contains("content") && json.hasPrefix(cut) && cut != json)
        // A whole call before it does not make the answer complete. It is when the last mark of the last call is there, even if the model wanted to say more.
        r = ask("What is the weather in Oslo, and what time is it there? Ask for both at once."); r.tools = [ModelTests.weather, ModelTests.clock]; let both = try await all(r), ends = both.answer.tokens.indices.filter { both.answer.tokens[$0] == OutputParser.callEnd }
        try #require(both.calls.map(\.name) == ["get_weather", "get_time"] && ends.count == 2); r.limit = ends[1]; let one = try await all(r); #expect(one.finish == .limit && one.calls.map(\.name) == ["get_weather"] && one.cut != nil)
        r.limit = ends[1] + 1; let two = try await all(r); #expect(two.finish == .calls && two.calls.map(\.arguments) == both.calls.map(\.arguments) && two.cut == nil)
    }
    /// The model begins a call without `</think>`, and then the limit for reasoning strikes, at the start of the call and in the middle of the text for the file. The answer stays as it is without a limit. By itself, the model was never seen to
    /// begin a call like that. So here it cannot write `</think>`, and the marks for the start of a call and for the end of the answer (11) are likelier than usual.
    @Test func theLimitForReasoningDoesNotInterruptACall() async throws {
        var r = ask("Save the text \"The ferry leaves at seven.\" in ferry.txt.", think: true); r.tools = [ModelTests.write]; r.sampling.bias = [OutputParser.thinkEnd: -100, OutputParser.callStart: 15, 11: 15]; let x = try await all(r), t = x.answer.tokens
        let begun = try #require(t.firstIndex(of: OutputParser.callStart)), inside = try #require(t.indices.first { $0 > begun && ModelTests.words.decode(Array(t[begun...$0])).hasSuffix("The ferry") })
        try #require(!t.contains(OutputParser.thinkEnd) && x.calls.map(\.arguments) == [["path": "ferry.txt", "content": "The ferry leaves at seven."]] && x.finish == .calls)
        for n in [begun + 1, inside + 1] { r.mostReasoning = n; let y = try await all(r); #expect(y.calls.map(\.arguments) == x.calls.map(\.arguments), "after \(n) of \(t.count) tokens"); #expect(y.answer.tokens == t, "after \(n) of \(t.count) tokens") }
    }
    @Test func theSameSeedGivesTheSameAnswer() async throws { var r = ask("Invent a name for a boat."); r.sampling = Sampling(); r.sampling.seed = 5; r.limit = 40; let a = try await all(r), b = try await all(r); #expect(a.text == b.text) }
    @Test func aWrongRequestDoesNotWaitForItsTurn() async throws {
        let dory = try await ModelTests.dory.get(); var wrong = ask("hi"); wrong.input = .conversation([Message(.user, String(repeating: "word ", count: 70_000))])
        for try await p in dory.respond(to: ask("Write a very long story about the sea.")) { if case .text = p {
            let start = Date(); await #expect(throws: DoryError.self) { try await all(wrong) }; #expect(Date().timeIntervalSince(start) < 2); break
        } }
    }
    @Test func aStoppedAnswerDoesNotSpoilTheNext() async throws {
        let dory = try await ModelTests.dory.get(), long = ask("Write a very long story about the sea."), start = Date()
        var n = 0; for try await p in dory.respond(to: long) { if case .text = p { n += 1; if n > 5 { break } } }
        let x = try await all(ask("What is the capital of France?")); #expect(x.text.contains("Paris")); #expect(Date().timeIntervalSince(start) < 60)
    }
}
extension Assistant { /// Returns when the model is free.
    func settled() {}
}
