// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation
import Testing
@testable import DoryTerminal

extension String { func trimmingEnd() -> String { String(reversed().drop { $0 == " " }.reversed()) } }
/// A chat in a small terminal, with a model that says what the test tells it to.
struct Stage {
    var talk: Talk; private(set) var screen = Screen(), glass: Glass, stays: [Line] = [], live: [Line] = []; let start = Date()
    init(_ width: Int = 80, _ height: Int = 40, weights: Weights? = .bits4, _ change: (inout ChatSettings) -> Void = { _ in }) {
        var s = ChatSettings(); s.version = "1.0"; s.folder = "~/model"; change(&s); talk = Talk(s); talk.now = start; glass = Glass(width, height); resize(width, height); if let weights { play(.loaded(weights, context: 1000)) }
    }
    mutating func resize(_ w: Int, _ h: Int) { glass.resize(w, h); screen.resize(w, h); talk.resize(w, h); draw() }
    /// What is drawn has to end up on the screen, and the lower end has to fit into the window.
    private mutating func draw(_ wishes: [Talk.Wish] = []) {
        if wishes.contains(.clear) { glass.feed(screen.clear()); stays = [] }; let p = talk.picture(); glass.feed(screen.show(p.said, p.live, cursor: p.cursor)); stays += p.said; live = p.live
        #expect(live.reduce(0) { $0 + $1.rows(talk.width) } < max(2, talk.height)); #expect(live.indices.contains(p.cursor.line) && p.cursor.column < talk.width); #expect(glass.cursor == (stays.count + p.cursor.line, p.cursor.column))
        var all = (stays + live).map { $0.string.trimmingEnd() }; while all.last == "" { all.removeLast() }; #expect(glass.lines == all)
    }
    @discardableResult mutating func play(_ events: Talk.Event...) -> [Talk.Wish] { events.flatMap { e in let w = talk.take(e); draw(w); return w } }
    @discardableResult mutating func press(_ keys: Key...) -> [Talk.Wish] { keys.flatMap { k in let w = talk.take(.key(k)); draw(w); return w } }
    @discardableResult mutating func send(_ s: String) -> [Talk.Wish] { press(Key(.pasted(s)), Key(.enter)) }
    /// The end of an answer that took so many tokens.
    @discardableResult mutating func end(_ f: Assistant.Finish = .end, tokens: Int = 61, prompt: Int = 1234, reused: Int = 0) -> [Talk.Wish] {
        var a = Answer(); a.tokens = Array(repeating: 1, count: tokens); a.loops = talk.loops; a.promptTokens = prompt; a.reused = reused; a.promptSeconds = 0.5; a.seconds = 2; return play(.piece(.done(f, a)), .ended(error: nil))
    }
    @discardableResult mutating func answer(_ s: String, reasoning: String = "") -> [Talk.Wish] { if !reasoning.isEmpty { play(.piece(.reasoning(reasoning))) }; play(.piece(.text(s))); return end() }
    /// Everything above the input, after the first lines with the name of the program.
    var above: [String] { let l = glass.lines; return Array(l[..<(l.firstIndex(of: String(repeating: "─", count: talk.width)) ?? l.count)].drop { !$0.isEmpty }.dropFirst().reversed().drop { $0.isEmpty }.reversed()) }
    var head: [String] { Array(glass.lines.prefix { !$0.isEmpty }) }
    /// The input with what is below it.
    var below: [String] { let l = glass.lines, rule = String(repeating: "─", count: talk.width); return Array(l[(l.firstIndex(of: rule) ?? l.count)...].filter { $0 != rule }) }
    var conversation: [Message] { if case .conversation(let m) = talk.request.input { return m }; return [] }
}

@Suite struct TalkTests {
    @Test func aQuestionAndItsAnswer() {
        var s = Stage { $0.stats = true }; #expect(s.head == ["  ╭───╮    dory2-metal 1.0", "──┤ ◉ ├──  Dory2.0-4B · 4-bit weights · 4 loops · normal reasoning", "  ╰───╯    ~/model"]); #expect(s.below == ["❯ Ask something, or type / for commands", "  ? for keys" + String(repeating: " ", count: 24) + "4-bit weights · 4 loops · normal reasoning"])
        #expect(s.send("what is **life**?\nTell me.") == [.ask]); #expect(s.conversation == [Message(.user, "what is **life**?\nTell me.")]); #expect(s.above == ["❯ what is **life**?", "  Tell me.", "", "◜ Reading… (0 s · esc to stop)"])
        s.talk.now = s.start + 3; s.play(.tick, .piece(.reasoning("Hmm, *life*.\nWell"))); #expect(s.above.dropFirst(3) == ["  Hmm, *life*.", "  Well", "", "◠ Reasoning… (3 s · 1 token · esc to stop)"])
        s.play(.piece(.text("It is:\n\n- **One:** a")), .piece(.text(" thing\n- **Tw"))); #expect(s.above.dropFirst(3) == ["○ Reasoned for 3 s · ctrl+o shows it", "", "◉ It is:", "", "  • One: a thing", "  • Tw", "", "◠ Answering… (3 s · 3 tokens · esc to stop)"])
        s.play(.piece(.text("o:** b"))); #expect(s.end() == []); #expect(s.above.dropFirst(5) == ["◉ It is:", "", "  • One: a thing", "  • Two: b", "", "  61 tokens at 30/s · 1,234 read in 0.50 s · 4 loops · 4-bit weights"])
        #expect(look(s.stays.last!) == "  «c|61»«d| tokens at »«bgreen|30»«d|/s · »«yellow|1,234»«d| read in »«yellow|0.50»«d| s · »«magenta|4»«d| loops · »«magenta|4»«d|-bit weights»")
        #expect(s.send("and then?") == [.ask]); #expect(s.conversation.map(\.text) == ["what is **life**?\nTell me.", "It is:\n\n- **One:** a thing\n- **Two:** b", "and then?"]); #expect(s.conversation[1].reasoning == "Hmm, *life*.\nWell"); s.end(reused: 1200); #expect(s.above.last == "  61 tokens at 30/s · 34 of 1,234 read in 0.50 s · 4 loops · 4-bit weights")
    }
    /// Never what was asked for, always what is there.
    @Test func whatReallyAnswers() {
        let loading = Stage(weights: nil); #expect(loading.glass.lines.first == "◜ Loading the model…"); #expect(loading.below.last == "  ? for keys")
        var s = Stage(weights: .bits8) { $0.wanted = .bits4; $0.loops = 2; $0.options = ["temperature 0.2", "seed 1"]; $0.unused = ["--keep"]; $0.request = { var r = Assistant.Request($0); r.briefly = true; return r } }
        #expect(s.head == ["  ╭───╮    dory2-metal 1.0", "──┤ ◉ ├──  Dory2.0-4B · 8-bit weights · 2 loops · short reasoning", "  ╰───╯    ~/model", "           temperature 0.2 · seed 1", "           These are 8-bit weights, although 4-bit weights were asked for.", "           --keep has no effect in a chat."])
        #expect(s.below.last!.hasSuffix("  8-bit weights · 2 loops · short reasoning")); #expect(s.talk.request.loops == 2 && s.talk.request.briefly && s.talk.request.think)
        s.send("/loops 1"); #expect(s.above == ["❯ /loops 1", "  From the next answer on, with 1 loop."]); s.send("/think off"); #expect(s.below.last!.hasSuffix("  8-bit weights · 1 loop · no reasoning")); #expect(s.talk.request.loops == 1 && !s.talk.request.think)
        s.send("/think normal"); #expect(s.talk.request.think && !s.talk.request.briefly); s.send("/think short"); #expect(s.talk.request.briefly)
        var small = Stage { $0.request = { var r = Assistant.Request($0); r.limit = 40; return r } }; #expect(small.head[1].hasSuffix(" · no reasoning")); small.send("/think normal"); #expect(small.above.last == "  With so few --max-tokens the model always answers at once."); #expect(small.below.last!.hasSuffix(" · no reasoning"))
        #expect(!Stage(weights: .bits4) { $0.wanted = .bits4 }.head.contains { $0.contains("although") }); #expect(Stage(40) { $0.unused = ["--host", "--port"] }.head.suffix(3) == ["~/model", "--host and --port have no effect in a", "chat."])
    }
    @Test func questionsCanBeTypedMeanwhile() {
        var s = Stage(weights: nil); #expect(s.send("one") == []); #expect(s.play(.loaded(.bits4, context: 1000)) == [.ask]); #expect(s.above == ["❯ one", "", "◜ Reading… (0 s · esc to stop)"])       // even before the model is there
        #expect(s.send("two") == []); #expect(s.send("three\nlines") == []); #expect(s.above.suffix(2) == ["❯ two", "❯ three lines"]); #expect(s.below == ["❯", "  ↑ takes the questions back" + String(repeating: " ", count: 8) + "4-bit weights · 4 loops · normal reasoning"])
        #expect(s.answer("First.") == [.ask]); #expect(s.conversation.map(\.text) == ["one", "First.", "two"]); s.press(Key(.up)); #expect(s.below.first == "❯ three"); #expect(s.answer("Second.") == []); #expect(s.press(Key(.enter)) == [.ask]); #expect(s.conversation.last?.text == "three\nlines")
    }
    @Test func stopping() {
        var s = Stage(); s.send("one"); #expect(s.press(Key(.escape)) == [.stop]); #expect(s.above == ["❯ one", "", "  Stopped before there was an answer. The model does not remember this", "  question."]); s.play(.piece(.text("late"))); #expect(!s.above.contains { $0.contains("late") })
        s.send("two"); s.play(.piece(.text("It **beg"))); #expect(s.press(.control("c")) == [.stop]); #expect(s.above.suffix(3) == ["◉ It beg", "", "  Stopped"]); s.send("go on"); #expect(s.conversation.map(\.text) == ["two", "It **beg", "go on"])
        s.send("next"); #expect(s.press(Key(.escape)) == [.stop, .ask]); s.play(.ended(error: "The GPU is gone")); #expect(s.above.last == "  The GPU is gone")
    }
    @Test func commands() {
        var s = Stage(); #expect(s.send("/copy") == []); #expect(s.above == ["❯ /copy", "  There is no answer yet."]); s.send("one"); s.answer("A **b**"); #expect(s.send("/copy") == [.copy("A **b**")]); s.play(.copied(true)); #expect(s.above.last == "  The last answer is in the clipboard, as Markdown.")
        s.send("/stats"); #expect(s.above.suffix(3) == ["❯ /stats", "  The speed is shown after every answer.", "  61 tokens at 30/s · 1,234 read in 0.50 s · 4 loops · 4-bit weights"]); s.send("/stats"); #expect(s.above.last == "  The speed is no longer shown.")
        s.send("/new"); s.send("/usr/bin is what?"); #expect(s.conversation.map(\.text) == ["/usr/bin is what?"]); s.end()
        for (q, a) in [("/loops 5", "  It takes a number from 1 to 4, for example /loops 2."), ("/loops", "  It takes a number from 1 to 4, for example /loops 2."), ("/think hard", "  It takes normal, short or off, for example /think short."), ("/nothing", "  There is no /nothing. /help lists what there is."), ("/new one", "  front.")] { s.press(Key(.pasted(q)), Key(.escape), Key(.enter)); #expect(s.above.last == a) }
        s.send("/help"); #expect(s.above.contains("  /copy    copy the last answer, as Markdown") && s.above.last == "  ctrl+z                back to the shell; fg returns"); #expect(s.press(.control("l")) == [.clear]); #expect(s.press(.control("z")) == [.sleep])
        for q in ["/exit", "/quit", "/bye", "exit", "quit"] { #expect(s.send(q) == [.leave]) }
        s.send("two"); s.play(.piece(.text("Now"))); s.send("/loops 2"); #expect(s.below.last!.hasPrefix("  From the next answer on, with 2 loops.")); #expect(s.above.suffix(3) == ["◉ Now", "", "◜ Answering… (0 s · 1 token · esc to stop)"])
    }
    /// The screen is as it was in the beginning, and the model knows nothing of what was there.
    @Test(arguments: ["/new", "/clear"]) func startingOver(_ command: String) {
        var s = Stage(80, 14) { $0.system = "Be kind." }; let start = s.glass.lines, any = Key(.left); s.send("one"); s.answer("Two:\n\n" + (3...20).map { "- \($0)\n" }.joined(), reasoning: "Hmm"); s.send("/help")
        #expect(s.send(command) == [.clear]); #expect(s.glass.lines.dropLast() == start.dropLast()); #expect(s.below.last == "  a new conversation; the model has forgotten the one before"); s.press(any); #expect(s.glass.lines == start)
        s.press(.control("o"), .control("o")); #expect(s.above == []); s.send("/stats"); #expect(s.above == ["❯ /stats", "  The speed is shown after every answer."]); s.send("/copy"); #expect(s.above.last == "  There is no answer yet.")             // nothing of the old answer comes back
        s.send("two"); #expect(s.conversation == [Message(.system, "Be kind."), Message(.user, "two")]); s.play(.piece(.text("Now"))); s.send("three"); #expect(s.send(command) == [.stop, .clear]); s.play(.piece(.text("late"))); s.press(any); #expect(s.glass.lines == start)
        s.send("/loops 2"); s.send(command); #expect(s.head.count == 3 && s.head[1].contains(" · 2 loops · ")); #expect(s.above == [])
        var early = Stage(weights: nil); let empty = early.glass.lines; early.send("one"); #expect(early.send(command) == [.clear]); early.press(any); #expect(early.glass.lines == empty); #expect(early.play(.loaded(.bits4, context: 1000)) == []); #expect(early.head.count == 3 && early.above == [])
    }
    @Test func theMenu() {
        var s = Stage(); s.press(Key(.text("/"))); #expect(s.below.count == 8 && s.below[1].hasPrefix("  /new") && s.below[7].hasPrefix("  /exit")); s.press(Key(.text("t"))); #expect(s.below == ["❯ /t", "  /think   how much the model reasons first (now normal)"])
        #expect(s.press(Key(.enter)) == []); #expect(s.below == ["❯ /think", "  /think normal   as much as it needs", "  /think short    only a little, for quicker answers", "  /think off      answer at once"]); s.press(Key(.down), Key(.enter)); #expect(s.above == ["❯ /think short", "  From the next answer on, with short reasoning."]); #expect(s.talk.thinking == .short)
        s.press(Key(.text("/lo")), Key(.tab), Key(.up), Key(.up), Key(.tab)); #expect(s.below.first == "❯ /loops 2"); s.press(Key(.escape)); #expect(s.below.count == 2); s.press(Key(.enter)); #expect(s.talk.loops == 2)
        s.press(Key(.text("?"))); #expect(s.below.count == 17); s.press(Key(.escape)); #expect(s.below.count == 2); s.press(Key(.text("a?"))); #expect(s.below.first == "❯ a?")
    }
    @Test func leaving() {
        var s = Stage(); s.press(Key(.text("x"))); #expect(s.press(.control("d")) == []); #expect(s.press(.control("c")) == []); #expect(s.below.first!.hasPrefix("❯ Ask")); #expect(s.press(.control("c")) == []); #expect(s.below.last!.hasPrefix("  ctrl+c again to leave")); s.press(Key(.left)); #expect(s.press(.control("c")) == []); #expect(s.press(.control("c")) == [.leave]); #expect(s.press(.control("d")) == [.leave])
        s.send("one"); #expect(s.press(.control("d")) == []); #expect(s.press(.control("d")) == [.leave])
    }
    @Test func reasoning() {
        var s = Stage(); let o = Key.control("o"); s.send("one"); s.play(.piece(.reasoning((1...9).map { "Thought \($0)" }.joined(separator: "\n")))); #expect(Array(s.above.dropFirst(2)) == ["  Thought 5", "  Thought 6", "  Thought 7", "  Thought 8", "  Thought 9", "", "◜ Reasoning… (0 s · 1 token · esc to stop)"])
        s.press(o); #expect(Array(s.above[2...10]) == (1...9).map { "  Thought \($0)" }); s.play(.piece(.reasoning("\nThought 10"))); s.answer("Yes."); #expect(s.above.suffix(5) == ["  Thought 10", "", "○ Reasoned for 0 s", "", "◉ Yes."]); s.press(o)
        s.send("two"); s.play(.piece(.reasoning("Quick")), .piece(.text("It"))); s.press(o); #expect(s.below.last!.hasPrefix("  the reasoning comes after the answer")); s.answer(" is."); #expect(s.above.suffix(6) == ["○ Reasoned for 0 s · ctrl+o shows it", "", "◉ It is.", "", "○ The reasoning before this answer", "  Quick"])
        s.press(o, o); #expect(s.above.suffix(2) == ["○ The reasoning before this answer", "  Quick"]); s.press(o); s.send("three"); s.answer("At once."); s.press(o); #expect(s.above.last == "◉ At once."); var hidden = Stage { $0.showsReasoning = false }; hidden.send("one"); hidden.play(.piece(.reasoning("Secret"))); #expect(hidden.above == ["❯ one", "", "◜ Reasoning… (0 s · 1 token · esc to stop)"])
    }
    @Test func limits() {
        var s = Stage(); s.send("one"); s.play(.piece(.text("A"))); s.end(.limit, tokens: 50, prompt: 10); #expect(s.above.last == "  The answer ends here, after 50 tokens: that is the limit from --max-tokens."); s.send("two"); s.play(.piece(.text("B"))); s.end(.limit, tokens: 100, prompt: 900)
        #expect(s.above.suffix(2) == ["  The answer ends here, after 100 tokens: the conversation is full. /new", "  starts over."]); #expect(s.below.last!.hasPrefix("  conversation 100 % full · /new   ")); s.send("/new"); s.press(Key(.left)); #expect(s.below.last!.hasPrefix("  ? for keys"))
        var data = Stage { $0.isData = true }; data.send("one"); data.answer("{\"a\": \"**b**\"}"); #expect(data.above.last == "◉ {\"a\": \"**b**\"}")
    }
    /// Text of others cannot do anything to the terminal, wherever it is shown.
    @Test func noOrdersForTheTerminal() {
        let bad = "\u{1B}]0;x\u{07}\u{1B}[2J\r\u{9B}1m"; var s = Stage { $0.folder = "~/a\u{1B}[1mb"; $0.options = ["seed \u{1B}c"] }; s.send(bad); s.play(.piece(.reasoning(bad)), .piece(.text(bad))); s.send(bad); s.play(.ended(error: bad)); s.press(.control("o"), Key(.pasted("/" + bad)), Key(.escape), Key(.enter), .control("r"), Key(.pasted(bad)))
        #expect(s.glass.unknown == []); #expect(!(s.stays + s.live).contains { $0.contains { $0.c.unicodeScalars.contains { $0.properties.generalCategory == .control } } })
    }
    /// Whatever happens, in windows of any size, what is on the screen fits together (`Stage.draw` looks at it every time).
    @Test func anythingCanHappen() {
        var g = Dice(6); let pieces = ["word ", "**", "\n", "\n\n", "- ", "```\n", "| a | b |\n|---|---|\n| 1 | 2 |\n", "漢字", "🎉 ", "`x`", "\\(x^2\\)", "a much longer piece of text that goes on for a while, with several words "]
        let keys = [Key(.enter), Key(.escape), Key(.up), Key(.down), Key(.tab), Key(.left), Key(.backspace), Key(.pasted("two\nlines")), Key(.text("/")), Key(.text("/loops 2")), Key(.text("?")), Key(.text("hi 漢")), Key(.text("a longer question about something that matters"))] + ["c", "d", "l", "o", "r", "u", "w", "y", "a"].map { Key.control($0) }
        for round in 0..<60 {
            let low = round % 3 == 0, sizes = low ? [(40, 9), (40, 9)] : [(100, 60), (61, 60), (40, 60), (24, 60)]; let (w, h) = sizes.randomElement(using: &g)!; var s = Stage(w, low ? Int.random(in: 4...10, using: &g) : h, weights: .bits8) { $0.stats = true }
            for step in 0..<80 {
                if step == 40 { s.press(.control("u"), Key(.pasted("/new")), Key(.enter)) }
                switch Int.random(in: 0..<10, using: &g) {
                case 0..<5: s.press(keys.randomElement(using: &g)!)
                case 5: s.play(.piece(.reasoning(pieces.randomElement(using: &g)!)))
                case 6, 7: s.play(.piece(.text(pieces.randomElement(using: &g)!)))
                case 8: s.end([.end, .limit].randomElement(using: &g)!)
                default: if low { s.play(.tick) } else { let (w, h) = sizes.randomElement(using: &g)!; s.resize(w, h) }
                }
            }
        }
    }
}
