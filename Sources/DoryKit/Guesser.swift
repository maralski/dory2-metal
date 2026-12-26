// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
/// Guesses the next tokens by looking up what followed the same words earlier, in the question or in the answer.
///
/// The model checks several guesses in one call, which takes hardly longer than a call with one token. It still picks every token itself,
/// and a guess only counts if it is the token the model picks, so guessing changes the speed and not the answer (except where two tokens
/// score almost the same: calls of different sizes round differently).
struct Guesser {
    private static let longest = 6, resume = 0                    // longest run of equal tokens to look for; the class "carry on after a changed word"
    private struct Run: Hashable { var a: UInt64, b: UInt64 }     // up to 6 tokens of 17 bits
    private var text: [Int] = [], place: [[Run: Int]] = Array(repeating: [:], count: longest + 1)
    /// How often the next guessed token was right, by the length of the run that matched: starts from typical values and is corrected on the way.
    private var right: [Double], tried: [Double] = Array(repeating: 6, count: longest + 1)
    private var source: Int?, run = 0
    private let cost: [Double]
    private(set) var offer: (kind: Int, at: Int, tokens: [Int])?
    /// The gain in speed that the last offer promises.
    private(set) var rate = 1.0

    /// `cost[n]` is the time of a call with n guesses, relative to a call without.
    init(_ ids: [Int], cost: [Double]) { self.cost = cost; right = [0.45, 0.15, 0.35, 0.5, 0.6, 0.7, 0.85].map { $0 * 6 }; add(ids) }

    private func key(_ end: Int, _ n: Int) -> Run {
        var k = Run(a: 0, b: 0); for i in end - n..<end { if end - i > 3 { k.b = k.b << 17 | UInt64(text[i]) } else { k.a = k.a << 17 | UInt64(text[i]) } }; return k
    }
    private mutating func add(_ tokens: [Int]) {
        for t in tokens { let at = text.count; if at > 0 { for n in 1...min(Guesser.longest, at) { place[n][key(at, n)] = at } }; text.append(t) }
    }
    private func lookUp() -> (kind: Int, at: Int)? {
        for n in stride(from: min(Guesser.longest, text.count), to: 0, by: -1) {
            if n <= 2, let s = source, s < text.count { return (Guesser.resume, s) }
            if let at = place[n][key(text.count, n)] { return (n, at) }
        }
        return nil
    }
    /// The n tokens from position `at` on; past the end of the text they repeat.
    private func ahead(_ at: Int, _ n: Int) -> [Int] { var x = Array(text[at..<min(at + n, text.count)]); let have = x.count; for i in have..<max(n, have) { x.append(x[i - have]) }; return x }

    /// Tokens to add to the next call. Empty if it does not pay off.
    mutating func propose() -> [Int] {
        guard let (kind, at) = lookUp() else { offer = nil; rate = 1; return [] }
        let p = right[kind] / tried[kind]; var good = 0.0, all = 1.0, best = (value: -0.15, n: 0, rate: 1.0)
        for n in 1..<cost.count { all *= n == 1 ? p : max(p, 0.8 * p + 0.2); good += all; let value = 0.85 * (1 + good) - cost[n]; if value > best.value { best = (value, n, (1 + good) / cost[n]) } }
        let x = Array(ahead(at, cost.count - 1).prefix(best.n)); offer = (kind, at, x); rate = best.rate; return x
    }
    /// The model accepted the first `n` guesses of the offer. `tokens` is all it wrote, the last one being its own.
    mutating func learn(_ n: Int, _ tokens: [Int]) {
        if let (kind, at, g) = offer {
            if !g.isEmpty { right[kind] += Double(n); tried[kind] += Double(min(n + 1, g.count)) }
            run = (kind == Guesser.resume || kind == Guesser.longest ? run : 0) + n
            if n < g.count { source = run >= 3 || kind >= 4 ? at + n + 1 : nil }                   // a changed word in copied text: skip it and carry on
            else if kind == Guesser.resume && g.isEmpty { source = nil }
        }
        add(tokens)
    }
    /// The model wrote `tokens`, guessed elsewhere. Notes how many of the words looked up here would have been right.
    mutating func other(_ tokens: [Int]) {
        if let (kind, at, _) = offer {
            let n = tokens.count, found = ahead(at, n), same = zip(tokens, found).prefix { $0 == $1 }.count
            right[kind] += Double(same); tried[kind] += Double(min(same + 1, n)); run = (kind == Guesser.resume || kind == Guesser.longest ? run : 0) + same
            source = same == n || tokens[(same + 1)...] == found[(same + 1)...] && (run >= 3 || kind >= 4) ? at + n : nil
        }
        add(tokens)
    }
}
