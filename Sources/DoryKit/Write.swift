// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// What `write` did. `reused` tokens of the prompt were still known from the last answer and did not have to be read again.
public struct Answer: Sendable {
    public init() {}
    public var tokens: [Int] = [], loops = 0, promptTokens = 0, reused = 0, promptSeconds = 0.0, seconds = 0.0
    /// Calls of the full model without guesses, with guesses looked up in the text and with guesses from a draft; and how many guesses were right.
    public var calls = (plain: 0, lookup: 0, draft: 0), right = (lookup: 0, draft: 0), drafted = 0
    public var tokensPerSecond: Double { seconds > 0 ? Double(max(tokens.count - 1, 0)) / seconds : 0 }
}

extension Dory {
    /// The tokens that end an answer.
    public static let ends: Set<Int> = [2, 11]
    /// The token that starts a message.
    static let messageStart = 10
    /// Time of a call with n guesses, relative to a call without. Decides how much to guess.
    static let callTime = [1.0, 1.06, 1.1, 1.16, 1.22, 1.32, 1.42, 1.55]
    /// Loops for which a draft pays off, the gain in speed that looking up has to promise to be used instead, and how sure a draft has to be of a token to go on.
    static let draftLoops = 2...4, lookUpFrom = [1, 1, 1.3, 1.45, 1.6], draftSure = 0.7, longestDraft = 7

    /// Writes on after `prompt` until the answer ends or has `limit` tokens. `each` gets every token as soon as it is known and returns false to stop.
    /// With `guess`, several tokens are guessed ahead and checked in one call: looked up in the text (Guesser.swift) or, with 2 to 4 loops, written by the
    /// same weights run with one loop. The model still picks every token itself. With `reuse`, the part that the prompt shares with the last text is
    /// not read again.
    public func write(after prompt: [Int], limit: Int = 3000, loops: Int? = nil, sampling: Sampling = Sampling(), guess: Bool = true, draft: Bool? = nil, reuse: Bool = true, each: (Int) -> Bool = { _ in true }) throws -> Answer {
        try write(after: prompt, limit: limit, loops: loops, sampling: sampling, guide: nil, guess: guess, draft: draft, reuse: reuse, each: each)
    }
    /// Tokens to add in place of the model's own once an answer has `after` tokens, unless one of `unless` is among them by then.
    struct Interruption { var after: Int, unless: Set<Int>, tokens: [Int]
        /// Whether to add them to this answer, to which the limit allows `room` more tokens.
        func belongs(in answer: ArraySlice<Int>, room: Int) -> Bool { room > tokens.count && !answer.contains(where: unless.contains) }
    }
    /// `lasting`: how many tokens of the prompt the conversation's next one starts with, too, if what follows them is for this answer only.
    func write(after prompt: [Int], lasting: Int? = nil, limit: Int = 3000, loops: Int? = nil, sampling: Sampling = Sampling(), guide: Guide?, interruption: Interruption? = nil, guess: Bool = true, draft: Bool? = nil, reuse: Bool = true, each: (Int) -> Bool = { _ in true }) throws -> Answer {
        precondition(!prompt.isEmpty && limit > 0); var a = Answer(), text = prompt, picker = Picker(sampling, guide); let start = Date(), end = prompt.count - 1, stays = min(lasting ?? end, end)
        if reuse { a.reused = try resume(prompt, stays: stays, loops: loops ?? self.loops) } else { try reset(loops: loops) }
        // Later prompts often share the system message, everything before one of the last messages, or everything up to where the model starts to think. Some
        // programs end every prompt with one or two messages about the state of things, and replace them in the next one. If only `lasting` tokens stay, the next
        // question goes on from there. Where that is in the last message, the end of the prompt needs no state of its own: the few tokens in between are read quickly.
        let starts = prompt.indices.filter { prompt[$0] == Dory.messageStart }, ends = stays > starts.dropLast().last ?? 0 ? [stays] : [stays, end]
        let marks = reuse ? (starts.dropFirst().prefix(1) + starts.dropLast().suffix(3) + ends).sorted() : []; var new = 0
        for m in marks where m > seen && m < prompt.count { _ = try read(text: Array(prompt[seen..<m])); try remember(new: new); new += 1 }
        var token = picker.pick(try read(text: Array(prompt[seen...])).baseAddress!, at: text.count).token; picker.wrote(token); text.append(token)
        a.loops = self.loops; a.promptTokens = prompt.count; a.promptSeconds = Date().timeIntervalSince(start); let begin = Date(), draft = guess && (draft ?? Dory.draftLoops.contains(self.loops))
        var guesser = Guesser(text, cost: Dory.callTime), go = each(token), interruption = interruption
        while go, !picker.isLost, !Dory.ends.contains(token), text.count - prompt.count < limit {
            if let i = interruption, text.count - prompt.count >= i.after {
                interruption = nil
                if i.belongs(in: text[prompt.count...], room: limit - (text.count - prompt.count)) {
                    for t in i.tokens where go { picker.wrote(t); text.append(t); go = each(t) }; guard go else { break }
                    token = picker.pick(try read(text: Array(text[seen...])).baseAddress!, at: text.count).token; picker.wrote(token); text.append(token); guesser.other(i.tokens + [token]); go = each(token); continue
                }
            }
            var g: [Int] = []; enum Source { case plain, lookup, draft }; var source = Source.plain; let room = min(limit - (text.count - prompt.count) - 1, Dory.longestDraft)
            if guess { g = guesser.propose(); source = g.isEmpty ? .plain : .lookup }
            if draft, guesser.rate < Dory.lookUpFrom[self.loops], room > 0 {
                g = []; source = .draft; startDraft(); var next = token, sure = true, ahead = picker
                while sure, g.count < room, !Dory.ends.contains(next) { let (t, p) = ahead.pick(try readDraft(next).baseAddress!, at: text.count + g.count); g.append(t); ahead.wrote(t); next = t; sure = p >= Dory.draftSure }
                a.drafted += g.count
            }
            let rows = try read([token] + g, sure: 1, all: true); var right = 0, kept = false
            while true {
                let scores = rows.baseAddress! + right * Dory.words; token = picker.pick(scores, at: text.count).token
                if picker.doubts(token) {                             // the word after it shows whether it ends the text
                    if right < g.count, token == g[right] { if !picker.endsText(token, before: scores + Dory.words) { token = picker.pick(scores, at: text.count, insteadOf: token).token } } else {
                        let scores = Array(UnsafeBufferPointer(start: scores, count: Dory.words)); keep(1 + right); kept = true                   // not guessed: read it, but do not keep it yet
                        if !picker.endsText(token, before: try read([token], sure: 0, all: true).baseAddress!) { token = picker.pick(scores, at: text.count, insteadOf: token).token }; keep(0)
                    }
                }
                picker.wrote(token); text.append(token); go = each(token)
                if kept || !go || picker.isLost || Dory.ends.contains(token) || text.count - prompt.count >= limit || right == g.count || token != g[right] { break }
                right += 1
            }
            if !kept { keep(1 + right) }; let wrote = Array(text[(text.count - 1 - right)...])
            switch source {
            case .plain: a.calls.plain += 1; if guess { guesser.learn(right, wrote) }
            case .lookup: a.calls.lookup += 1; a.right.lookup += right; guesser.learn(right, wrote)
            case .draft: a.calls.draft += 1; a.right.draft += right; guesser.other(wrote)
            }
        }
        if go, picker.isLost { throw JSONGuide.lost }
        a.tokens = Array(text[prompt.count...]); a.seconds = Date().timeIntervalSince(begin); return a
    }
}
