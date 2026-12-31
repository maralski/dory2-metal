// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

/// How a chat starts.
public struct ChatSettings: Sendable {
    /// Of this program, for the first lines.
    public var version = ""
    /// Where the model comes from, and further options that shape the answers, such as "temperature 0.2".
    public var folder = "", options: [String] = []
    /// The weights that were asked for, if any were, and options that mean nothing to a chat. The chat says so when it does not follow.
    public var wanted: Weights?, unused: [String] = []
    /// Instructions for the whole conversation.
    public var system: String?
    public var loops = 4
    /// Whether the speed is shown after an answer, and the reasoning while the model reasons.
    public var stats = false, showsReasoning = true
    /// The answers are JSON or something else that is no Markdown.
    public var isData = false
    /// Where earlier questions are kept.
    public var history: URL?
    /// Turns a conversation into a request, with everything that was asked for on the command line.
    public var request: @Sendable ([Message]) -> Assistant.Request = { Assistant.Request($0) }
    public init() {}
}

/// A conversation in a terminal: what is to be seen, and what each key does. It asks no model and writes to no terminal itself, so tests can go through it step by step.
struct Talk {
    enum Event: Sendable { case key(Key), loaded(Weights, context: Int), piece(Assistant.Output), ended(error: String?), tick, copied(Bool) }
    /// What the caller has to do: ask the model for an answer to `request`, stop it, and so on.
    enum Wish: Equatable { case ask, stop, copy(String), clear, sleep, leave }
    enum Thinking: String, CaseIterable { case normal, short, off }
    /// An answer that is being written.
    private struct Reply {
        let question: String, start: Date; var text = "", reasoning = "", tokens = 0, reasonedUntil: Date?, end: (Assistant.Finish, Answer)?
        var markdown: Markdown, thoughts: Flow, recent: [Line] = [], isMarked = false
    }

    let settings: ChatSettings; private(set) var weights: Weights?, loops: Int, thinking: Thinking; private let asked: Thinking      // `asked`: on the command line
    /// The time, to be set before every event.
    var now = Date(); private(set) var width = 80, height = 24
    private var context = Int.max, used = 0, talk: [Message], reply: Reply?, waiting: [String] = [], editor: Editor, past: History
    private var out: [Line] = [], begun = false, stats: Bool, showsAll = false, owesThoughts = false, lastThoughts = "", lastAnswer: Answer?
    private var note: String?, armed: Key?, showsKeys = false, chosen = 0, dismissed = false, frame = 0           // `armed`: a key that has to be pressed once more

    init(_ settings: ChatSettings) {
        self.settings = settings; loops = settings.loops; stats = settings.stats; asked = Talk.thinking(settings.request([Message(.user, "")])); thinking = asked
        talk = settings.system.map { [Message(.system, $0)] } ?? []; past = History(file: settings.history); editor = Editor(history: past.read())
    }
    /// The window has another size. Lines that stay were broken for the old one, but all that can still change follows.
    mutating func resize(_ w: Int, _ h: Int) {
        height = h; guard w != width else { return }; width = w; guard let r = reply else { return }; reply!.markdown.width = textWidth
        if showsAll || r.reasoning.isEmpty { reply!.thoughts.width = textWidth } else { reply!.thoughts = Flow(width: textWidth, style: .dim); reply!.thoughts.add(r.reasoning); reply!.recent = reply!.thoughts.finished().filter { !$0.isEmpty }.suffix(5) }
    }
    /// Whether something moves by itself, so that there should be ticks.
    var isBusy: Bool { reply != nil || weights == nil }
    /// The conversation so far, for the model.
    var request: Assistant.Request {
        var r = settings.request(talk + [Message(.user, reply?.question ?? "")]); r.goesOn = true; r.loops = loops
        if thinking != asked { r.think = thinking != .off; r.briefly = thinking == .short }; return r
    }
    private static func thinking(_ r: Assistant.Request) -> Thinking { !r.reasons ? .off : r.briefly ? .short : .normal }

    mutating func take(_ e: Event) -> [Wish] {
        switch e {
        case .key(let k): return press(k)
        case .loaded(let w, let n): weights = w; context = n; head(); return next()
        case .piece(let p): add(p); return []
        case .ended(let error): return finish(error: error)
        case .tick: frame += 1; return []
        case .copied(let done): tell([], done ? "The last answer is in the clipboard, as Markdown." : "Copying did not work.", wrong: !done); return []
        }
    }

    // MARK: - the model

    private mutating func ask(_ q: String) -> [Wish] {
        say(question(q)); lastThoughts = ""; reply = Reply(question: q, start: now, markdown: Markdown(width: textWidth), thoughts: Flow(width: textWidth, style: .dim))
        if settings.isData { reply!.markdown.add("```\n") }; return [.ask]
    }
    /// The next one of the questions that were typed in the meantime.
    private mutating func next() -> [Wish] { guard reply == nil, weights != nil, !waiting.isEmpty else { return [] }; return ask(waiting.removeFirst()) }

    private mutating func add(_ p: Assistant.Output) {
        guard reply != nil else { return }
        switch p {
        case .reasoning(let s): reply!.tokens += 1; reply!.reasoning += s; reply!.thoughts.add(s); let rows = reply!.thoughts.finished(); if showsAll { show(thoughts: rows) } else { reply!.recent = (reply!.recent + rows.filter { !$0.isEmpty }).suffix(5) }
        case .text(let s): endReasoning(); reply!.tokens += 1; reply!.text += s; reply!.markdown.add(s); let lines = reply!.markdown.finished(); show(answer: lines)
        case .calling, .arguments, .call: break
        case .done(let f, let a): reply!.end = (f, a)
        }
    }
    private mutating func show(thoughts: [Line]) { guard !thoughts.isEmpty else { return }; if !reply!.isMarked { gap(); reply!.isMarked = true }; out += thoughts.map { $0.isEmpty ? [] : Line.spaces(2) + $0 } }
    /// The mark of the model stands before its first line.
    private mutating func show(answer lines: [Line]) { guard !lines.isEmpty else { return }; let first = !reply!.isMarked; if first { gap(); reply!.isMarked = true }; out += marked(lines, first: first) }
    private func marked(_ lines: [Line], first: Bool) -> [Line] { lines.enumerated().map { i, l in i == 0 && first ? Line("◉ ", .cyan) + l : l.isEmpty ? [] : Line.spaces(2) + l } }
    private mutating func endReasoning() {
        guard let r = reply, !r.reasoning.isEmpty, r.reasonedUntil == nil else { return }
        if showsAll { reply!.thoughts.end(); show(thoughts: reply!.thoughts.finished()) }; reply!.reasonedUntil = now; reply!.isMarked = false; lastThoughts = r.reasoning
        say([Line("○ Reasoned for \(time(now.timeIntervalSince(r.start)))" + (showsAll || !settings.showsReasoning ? "" : " · ctrl+o shows it"), .dim)])
    }
    /// The answer is complete, was stopped, or failed. What there is of it stays in the conversation.
    private mutating func finish(error: String? = nil, stopped: Bool = false) -> [Wish] {
        guard reply != nil else { return [] }; endReasoning()
        // Text that breaks off stays as it looked last: bold, although the end of it never came.
        if stopped || error != nil || reply!.end?.0 == .limit { show(answer: reply!.markdown.finished() + reply!.markdown.open()) } else { reply!.markdown.end(); show(answer: reply!.markdown.finished()) }; let r = reply!; reply = nil
        if !r.text.isEmpty { talk += [Message(.user, r.question), Message(.assistant, r.text, reasoning: r.reasoning.isEmpty ? nil : r.reasoning)] }
        if let error { say(message(error, .red)) }; if stopped { say(message("Stopped" + (r.text.isEmpty ? " before there was an answer. The model does not remember this question." : ""), .yellow)) }
        if let (f, a) = r.end {
            lastAnswer = a; used = a.promptTokens + a.tokens.count
            if f == .limit { say(message("The answer ends here, after \(count(a.tokens.count)) tokens: " + (used >= context ? "the conversation is full. /new starts over." : "that is the limit from --max-tokens."), .yellow)) }
            if stats { say(speed(a)) }
        }
        if owesThoughts { say(thoughts(r.reasoning)); owesThoughts = false }; return next()
    }
    private mutating func stop() -> [Wish] { guard reply != nil else { return [] }; return [.stop] + finish(stopped: true) }

    // MARK: - keys

    private mutating func press(_ k: Key) -> [Wish] {
        let again = armed == k; armed = nil; note = nil; let text = editor.string, menu = menu, choice = menu.isEmpty ? nil : menu[min(chosen, menu.count - 1)]
        /// Asks for the same key once more, to be sure.
        func arm(_ s: String) { armed = k; note = s }
        switch (k.kind, k.control) {
        case (.text("c"), true) where editor.search == nil:
            if reply != nil { return stop() }; if !editor.isEmpty { editor.set(""); return [] }; if again { return [.leave] }; arm("ctrl+c again to leave"); return []
        case (.text("d"), true) where editor.isEmpty: if reply == nil || again { return [.leave] }; arm("ctrl+d again to leave without the rest of the answer"); return []
        case (.text("l"), true): return [.clear]
        case (.text("z"), true): return [.sleep]
        case (.text("o"), true): toggleReasoning(); return []
        case (.escape, _) where editor.search == nil:
            if !menu.isEmpty { dismissed = true } else if showsKeys { showsKeys = false } else if reply != nil { return stop() } else if !editor.isEmpty { if again { editor.set("") } else { arm("esc again to clear") } }
            return []
        case (.text("?"), false) where editor.isEmpty: showsKeys.toggle(); return []
        case (.up, _) where !menu.isEmpty: chosen = (chosen + menu.count - 1) % menu.count; return []
        case (.down, _) where !menu.isEmpty: chosen = (chosen + 1) % menu.count; return []
        case (.tab, _) where editor.search == nil: if let choice { complete(choice) }; return []
        case (.enter, false) where choice != nil && !k.alt && !k.shift: if choice!.opens { complete(choice!); return [] }; editor.set(""); return run(choice!.text) ?? []
        case (.up, _) where editor.isEmpty && !waiting.isEmpty: editor.set(waiting.joined(separator: "\n")); waiting = []; return []
        default: break
        }
        let result = editor.press(k, width: room); if editor.string != text { chosen = 0; dismissed = false; showsKeys = false }
        if case .sent(let s) = result { return send(s) }; return []
    }
    private mutating func send(_ s: String) -> [Wish] {
        let q = s.trimmingCharacters(in: .whitespacesAndNewlines); guard !q.isEmpty else { return [] }; if let done = run(q) { return done }
        if s.first != " " { if editor.history.last != q { editor.history.append(q); past.add(q) } }                                          // as in many shells, a space in front keeps it out of the history
        waiting.append(q); return next()
    }
    private mutating func toggleReasoning() {
        showsAll.toggle(); owesThoughts = false; guard showsAll else { return note = "reasoning is folded away" }; note = "reasoning is shown in full"
        guard let r = reply else { if !lastThoughts.isEmpty { say(thoughts(lastThoughts)) }; return }
        if r.reasonedUntil != nil { owesThoughts = true; note = "the reasoning comes after the answer" } else if !r.reasoning.isEmpty { reply!.thoughts = Flow(width: textWidth, style: .dim); reply!.thoughts.add(r.reasoning); reply!.recent = []; let rows = reply!.thoughts.finished(); show(thoughts: rows) }
    }
    /// The reasoning that led to an answer above
    private func thoughts(_ s: String) -> [Line] { var f = Flow(width: textWidth, style: .dim); f.add(s); f.end(); return [Line("○ The reasoning before this answer", .dim)] + f.finished().map { $0.isEmpty ? [] : Line.spaces(2) + $0 } }

    // MARK: - commands

    /// `opens`: it needs a value, which the menu offers next.
    private struct Choice { let text: String, about: String; var opens = false }
    private var choices: [Choice] {
        [Choice(text: "/new", about: "start over with a clear screen; the model forgets this conversation"), Choice(text: "/copy", about: "copy the last answer, as Markdown"),
         Choice(text: "/loops", about: "how often each word passes through the model (now \(loops))", opens: true), Choice(text: "/think", about: "how much the model reasons first (now \(thinking.rawValue))", opens: true),
         Choice(text: "/stats", about: stats ? "no longer show the speed after an answer" : "show the speed after every answer"), Choice(text: "/help", about: "commands and keys"), Choice(text: "/exit", about: "leave, as ctrl+d does")]
    }
    private var values: [Choice] {
        zip(1...4, ["the fastest, for simple questions", "clearly faster than 4", "a little faster than 4", "the best answers"]).map { Choice(text: "/loops \($0)", about: $1) } + zip(Thinking.allCases, ["as much as it needs", "only a little, for quicker answers", "answer at once"]).map { Choice(text: "/think \($0.rawValue)", about: $1) }
    }
    /// What the text could become.
    private var menu: [Choice] { let s = editor.string; guard s.hasPrefix("/"), !dismissed, editor.search == nil else { return [] }; return (s.contains(" ") ? values : choices).filter { $0.text.hasPrefix(s) } }
    private mutating func complete(_ c: Choice) { editor.set(c.text + (c.opens ? " " : "")); chosen = c.opens ? max(0, self.menu.firstIndex { $0.text.hasSuffix(" \(loops)") || $0.text.hasSuffix(" \(thinking.rawValue)") } ?? 0) : 0 }

    /// Nil if it is no command but a question.
    private mutating func run(_ s: String) -> [Wish]? {
        if ["exit", "quit"].contains(s) { return [.leave] }; guard s.hasPrefix("/"), !s.contains("\n") else { return nil }
        let words = s.split(separator: " ").map(String.init), name = words.first ?? "", value = words.dropFirst().joined(separator: " "); guard !name.dropFirst().contains(where: { !$0.isLetter }), name.count > 1 else { return nil }
        let line = Line("❯ " + s, .dim).cut(width); if !value.isEmpty, choices.contains(where: { $0.text == name && !$0.opens }) || ["/clear", "/quit", "/bye"].contains(name) { tell(line, "\(name) stands alone. To ask about something that starts with it, put a word in front.", wrong: true); return [] }
        switch name {
        case "/exit", "/quit", "/bye": return [.leave]
        case "/new", "/clear":
            waiting = []; let wishes = stop(); talk = settings.system.map { [Message(.system, $0)] } ?? []; used = 0; lastThoughts = ""; lastAnswer = nil
            out = []; begun = false; if weights != nil { head() }; note = "a new conversation; the model has forgotten the one before"; return wishes + [.clear]                    // the screen is as it was in the beginning, too
        case "/copy": if let a = talk.last(where: { $0.role == .assistant })?.text { return [.copy(a)] }; tell(line, "There is no answer yet.", wrong: true)
        case "/loops": if let n = Int(value), (1...4).contains(n) { loops = n; tell(line, "From the next answer on, with \(Talk.named(n)).") } else { tell(line, "It takes a number from 1 to 4, for example /loops 2.", wrong: true) }
        case "/think":
            guard let t = Thinking(rawValue: value) else { tell(line, "It takes normal, short or off, for example /think short.", wrong: true); break }
            thinking = t; thinking = Talk.thinking(request); if thinking == t { tell(line, "From the next answer on, with \(Talk.named(t)).") } else { tell(line, "With so few --max-tokens the model always answers at once.", wrong: true) }
        case "/stats": stats.toggle(); tell(line, stats ? "The speed is shown after every answer." : "The speed is no longer shown."); if stats, reply == nil, let a = lastAnswer { out += speed(a) }
        case "/help": if reply != nil { showsKeys = true } else { let n = choices.map(\.text.count).max()! + 3; say([line] + choices.map { Line("  " + $0.text.padding(toLength: n, withPad: " ", startingAt: 0), .cyan) + Line($0.about, .dim) } + [[]] + keys(width)) }
        default: tell(line, "There is no \(name). /help lists what there is.", wrong: true)
        }
        return []
    }

    // MARK: - lines that stay

    private mutating func gap() { if begun { out.append([]) }; begun = true }
    private mutating func say(_ lines: [Line]) { gap(); out += lines }
    /// What a command did. While an answer is being written, only for a moment and below, so as not to cut it in two.
    private mutating func tell(_ command: Line, _ s: String, wrong: Bool = false) { if reply != nil { note = s } else { say((command.isEmpty ? [] : [command]) + message(s, wrong ? .red : .dim)) } }
    private func message(_ s: String, _ style: Style) -> [Line] { Line(s, style).split(omittingEmptySubsequences: false) { $0.c == "\n" }.flatMap { Line($0).wrapped(textWidth) }.map { Line.spaces(2) + $0 } }
    private func speed(_ a: Answer) -> [Line] { listed(statistics(a, weights ?? .bits8), textWidth).map { Line.spaces(2) + $0 } }
    /// What was asked, on a patch of grey. Of a very long text only the beginning.
    private func question(_ q: String) -> [Line] {
        let rows = Line(Editor.clean(q)).split(omittingEmptySubsequences: false) { $0.c == "\n" }.flatMap { Line($0).wrapped(max(8, width - 3)) }, most = 12, shown = rows.count > most ? Array(rows.prefix(most - 2)) : rows, n = (shown.map(\.columns).max() ?? 0) + 1
        let lines = shown.enumerated().map { i, row in (Line(i == 0 ? "❯ " : "  ", .dim) + row + Line.spaces(n - row.columns)).adding(.shade) }; return lines + (shown.count < rows.count ? [Line("  … \(rows.count - shown.count) more lines", .dim)] : [])
    }
    static func named(_ n: Int) -> String { n == 1 ? "1 loop" : "\(n) loops" }
    static func named(_ t: Thinking) -> String { t == .off ? "no reasoning" : t.rawValue + " reasoning" }
    /// What answers: always the weights that were loaded, not the ones that were asked for.
    private var engine: String { ([weights?.name].compactMap { $0 } + [Talk.named(loops), Talk.named(thinking)]).joined(separator: " · ") }
    /// The name of the program with its sign, and what is going to answer.
    private mutating func head() {
        let sign: [Line] = [Line("  ╭───╮  ", .cyan), Line("──", .yellow) + Line("┤ ", .cyan) + Line("◉", .yellow) + Line(" ├", .cyan) + Line("──", .yellow), Line("  ╰───╯  ", .cyan)]
        var text: [Line] = [Line("dory2-metal", .bold) + Line(" " + settings.version, .dim), Line("Dory2.0-4B · " + engine), Line(settings.folder, .dim)]; if !settings.options.isEmpty { text.append(Line(settings.options.joined(separator: " · "), .dim)) }
        if let w = settings.wanted, let weights, w != weights { text.append(Line("These are \(weights.name), although \(w.name) were asked for.", .yellow)) }
        if !settings.unused.isEmpty { text.append(Line(settings.unused.joined(separator: " and ") + (settings.unused.count == 1 ? " has" : " have") + " no effect in a chat.", .yellow)) }
        let wide = width > (text.map(\.columns).max() ?? 0) + 11; say(text.enumerated().flatMap { i, l in wide ? [(i < 3 ? sign[i] : Line.spaces(9)) + Line.spaces(2) + l] : l.wrapped(width) })
    }

    // MARK: - lines that change

    private var textWidth: Int { max(8, width - 4) }                                            // two columns are free on either side
    private var room: Int { max(8, width - 3) }                                                 // for the text that is typed, with a column for the cursor at the end
    /// What is new above, and the lower end with the cursor in it.
    mutating func picture() -> (said: [Line], live: [Line], cursor: (line: Int, column: Int)) {
        let below = input(); var (top, goesOn) = progress(rows: max(1, height - 2 - below.lines.count)); if begun, !goesOn { top.insert([], at: 0) }
        let extra = max(0, top.count + below.lines.count - (height - 1)); defer { out = [] }                           // in a very low window
        let live = Array((top + below.lines).dropFirst(extra)); return (out, live, (max(0, top.count + below.cursor.line - extra), min(below.cursor.column, width - 1)))
    }
    /// How the input disappears in the end.
    mutating func farewell() -> [Line] { defer { out = [] }; return out }

    /// The part of the answer that can still change, and what the model is doing. `goesOn`: it belongs to the lines right above.
    private func progress(rows: Int) -> (lines: [Line], goesOn: Bool) {
        let sign = Line(String(Array("◜◠◝◞◡◟")[frame % 6]) + " ", .cyan); guard let r = reply else { return (weights == nil ? [sign + Line("Loading the model…", .dim), []] : [], false) }
        let doing = r.text.isEmpty ? r.reasoning.isEmpty ? "Reading" : "Reasoning" : "Answering"; var parts = [time(now.timeIntervalSince(r.start))]; if r.tokens > 0 { parts.append(r.tokens == 1 ? "1 token" : "\(count(r.tokens)) tokens") }; parts.append("esc to stop")
        let status = (sign + Line(doing + "…", .cyan) + Line(" (" + parts.joined(separator: " · ") + ")", .dim)).cut(width); var open: [Line] = []
        if !r.text.isEmpty { open = marked(r.markdown.open(), first: !r.isMarked) } else if !r.reasoning.isEmpty, settings.showsReasoning || showsAll {
            open = (showsAll ? [r.thoughts.open] : Array((r.recent + [r.thoughts.open].filter { !$0.isEmpty }).suffix(5))).map { $0.isEmpty ? [] : Line.spaces(2) + $0 }
        }
        var n = 0; let last = Array(open.reversed().prefix { n += $0.rows(width); return n <= rows - 3 }.reversed()); return (last + (last.isEmpty ? [] : [[]]) + [status, []], r.isMarked && !last.isEmpty)
    }
    /// Questions that wait, the text that is typed, and below it what the keys do or what a command could be.
    private func input() -> (lines: [Line], cursor: (line: Int, column: Int)) {
        let rule = Line(String(repeating: "─", count: width), .dim), queue = waiting.prefix(3).map { (Line("❯ ", .dim) + Line($0.replacingOccurrences(of: "\n", with: " "), .dim)).cut(width) }
        let e = editor.rows(room, most: max(1, min(12, height / 3))), menu = menu; var text = e.lines.enumerated().map { i, l in Line(i == 0 ? "❯ " : "  ", i == 0 ? .cyan : []) + l }
        if editor.isEmpty, talk.allSatisfy({ $0.role == .system }), reply == nil { text = [Line("❯ ", .cyan) + Line("Ask something, or type / for commands", .dim).cut(room)] }
        let lines = queue + [rule] + text + [rule]; var below: [Line] = []
        if !menu.isEmpty { let n = menu.map(\.text.count).max()! + 3; below = menu.enumerated().map { i, c in (Line("  " + c.text.padding(toLength: n, withPad: " ", startingAt: 0), i == chosen ? [.cyan, .bold] : .cyan) + Line(c.about, i == chosen ? [] : .dim)).cut(width) } }
        else if showsKeys { below = keys(width) } else { below = [footer(hidden: e.hidden)] }
        return (lines + below, (queue.count + 1 + e.cursor.line, e.cursor.column + 2))
    }
    private func footer(hidden: Int) -> Line {
        let full = used * 100 / max(1, context); var left = Line("  ? for keys", .dim)
        if let s = editor.search { left = Line("  " + (s.place == nil && !s.words.isEmpty ? "no question with: " : "search: "), .dim) + Line(s.words.replacingOccurrences(of: "\n", with: " "), .cyan) } else if let note { left = Line("  " + note, .yellow) }
        else if !waiting.isEmpty { left = Line("  ↑ takes the questions back", .dim) } else if hidden > 0 { left = Line("  \(hidden) more lines", .dim) } else if full >= 70 { left = Line("  conversation \(full) % full · /new", .yellow) } else if !editor.isEmpty { left = [] }
        let right = Line(weights == nil ? "" : engine + "  ", .dim), gap = width - left.columns - right.columns; if gap >= 2 { return left + Line.spaces(gap) + right }
        return editor.search != nil || note != nil || right.isEmpty ? left.cut(width) : Line("  ") + Line(right.trimmingEnd()).cut(max(1, width - 3))
    }
    private func keys(_ width: Int) -> [Line] {
        let all = [("enter", "send"), ("shift+enter, \\ enter", "new line"), ("↑ ↓", "earlier questions"), ("ctrl+r", "search them"), ("ctrl+a ctrl+e", "start, end of the line"), ("alt+← alt+→", "a word back, on"), ("ctrl+w", "cut the word before"), ("ctrl+u ctrl+k", "cut to the start, the end"),
                   ("ctrl+y", "put it back in"), ("ctrl+_", "undo"), ("tab", "complete a command"), ("ctrl+o", "show or fold the reasoning"), ("ctrl+l", "clear the screen"), ("esc", "stop the answer"), ("ctrl+c twice", "leave"), ("ctrl+z", "back to the shell; fg returns")]
        let cells = all.map { Line("  " + $0.padding(toLength: 22, withPad: " ", startingAt: 0), .cyan) + Line($1.padding(toLength: 30, withPad: " ", startingAt: 0), .dim) }, half = (cells.count + 1) / 2
        return width < 110 ? cells.map { $0.trimmingEnd().cut(width) } : (0..<half).map { (cells[$0] + ($0 + half < cells.count ? cells[$0 + half] : [])).trimmingEnd() }
    }
}

/// Text that is not Markdown, broken into rows while it is still being written.
struct Flow {
    var width: Int, style: Style = []; private var rest: Line = [], rows: [Line] = []
    init(width: Int, style: Style = []) { self.width = max(8, width); self.style = style }
    /// The last row can still change.
    var open: Line { rest.trimmingEnd() }
    mutating func add(_ s: String) {
        for (i, part) in Line(s, style).split(omittingEmptySubsequences: false, whereSeparator: { $0.c == "\n" }).enumerated() {
            if i > 0 { rows.append(open); rest = [] }; rest += part; let all = rest.breaks(width); rows += all.dropLast().map { Line(rest[$0]).trimmingEnd() }; rest = Line(rest[all.last!])
        }
    }
    mutating func end() { if !rest.isEmpty { rows.append(open); rest = [] } }
    /// The rows that have been finished since the last time.
    mutating func finished() -> [Line] { defer { rows = [] }; return rows }
}

// MARK: - numbers

extension Weights {
    /// For people to read.
    public var name: String { self == .bits4 ? "4-bit weights" : "8-bit weights" }
}
/// 1,234
func count(_ n: Int) -> String { var s = Array(String(n)), i = s.count - 3; while i > (n < 0 ? 1 : 0) { s.insert(",", at: i); i -= 3 }; return String(s) }
func time(_ s: Double) -> String { let n = Int(s); return n < 60 ? "\(n) s" : "\(n / 60) min \(n % 60) s" }
/// How fast an answer was, and what wrote it.
func statistics(_ a: Answer, _ w: Weights) -> [Line] {
    func part(_ number: String, _ style: Style, _ text: String) -> Line { Line(number, style) + Line(text, .dim) }
    return [part(count(a.tokens.count), .cyan, a.tokens.count == 1 ? " token at " : " tokens at ") + part(String(format: "%.0f", a.tokensPerSecond), [.green, .bold], "/s"),
            part(count(a.promptTokens - a.reused), .yellow, a.reused > 0 ? " of \(count(a.promptTokens)) read in " : " read in ") + part(String(format: "%.2f", a.promptSeconds), .yellow, " s"),                 // the rest was known from the last answer
            part("\(a.loops)", .magenta, a.loops == 1 ? " loop" : " loops"), part(String(w.name.prefix(1)), .magenta, String(w.name.dropFirst()))]
}
/// The parts one after the other, with dots between them. One that does not fit begins the next row.
func listed(_ parts: [Line], _ width: Int) -> [Line] {
    parts.dropFirst().reduce(into: Array(parts.prefix(1))) { rows, p in let row = rows.last! + Line(" · ", .dim) + p; if row.columns <= width { rows[rows.count - 1] = row } else { rows.append(p) } }
}
