// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Accelerate

/// How the next word is chosen from the scores. The defaults are the ones NVIDIA recommends; temperature 0 always takes the best score.
public struct Sampling: Sendable, Equatable {
    public var temperature: Double, topP: Double, seed: UInt64
    /// Only the `topK` likeliest words, and only words at least `minP` times as likely as the likeliest. 0 turns either off.
    public var topK = 0, minP = 0.0
    /// Lower the score of words that the answer already contains: once, for every time, and by a factor.
    public var presencePenalty = 0.0, frequencyPenalty = 0.0, repeatPenalty = 1.0
    /// Added to the scores of single tokens.
    public var bias: [Int: Double] = [:]
    public init(temperature: Double = 1, topP: Double = 0.95, seed: UInt64 = 0) { self.temperature = temperature; self.topP = topP; self.seed = seed }
    public static let greedy = Sampling(temperature: 0)
}

/// Picks words for one answer.
struct Picker {
    let sampling: Sampling
    private var written: [Int: Int] = [:]                             // how often the answer contains a token
    private let adjusts: Bool
    private var guide: Guide?
    init(_ s: Sampling, _ g: Guide? = nil) { sampling = s; guide = g; adjusts = s.presencePenalty != 0 || s.frequencyPenalty != 0 || s.repeatPenalty != 1 || !s.bias.isEmpty }
    /// The answer now contains this token too.
    mutating func wrote(_ token: Int) { if adjusts { written[token, default: 0] += 1 }; guide?.wrote(token) }

    /// Picks the token for this position of the text, and says how likely it was. The random draw depends only on the seed, the position and
    /// the token. So a draft mostly picks the token that the full model picks, and guessing changes the text of a seed only from where
    /// rounding swaps two tokens that are almost equal.
    func pick(_ scores: UnsafePointer<Float>, at position: Int) -> (token: Int, chance: Double) {
        guard adjusts else { return choose(scores, position) }
        var x = Array(UnsafeBufferPointer(start: scores, count: Dory.words)); let s = sampling
        for (id, n) in written {
            if s.repeatPenalty != 1 { x[id] = x[id] > 0 ? x[id] / Float(s.repeatPenalty) : x[id] * Float(s.repeatPenalty) }
            x[id] -= Float(s.presencePenalty + s.frequencyPenalty * Double(n))
        }
        for (id, b) in s.bias where x.indices.contains(id) { x[id] += Float(b) }
        return choose(x, position)
    }
    private func choose(_ scores: UnsafePointer<Float>, _ position: Int) -> (token: Int, chance: Double) {
        let temperature = sampling.temperature, heat = temperature == 0 ? 1 : temperature, part = 512                        // Accelerate, so that it is quick in debug builds too
        let tops = (0..<Dory.words / part).map { i in var top: Float = 0; vDSP_maxv(scores + i * part, 1, &top, vDSP_Length(part)); return top }
        let limit = tops.max()! - Float(16 * heat); var found = Picker.likeliest(scores, tops, above: limit)    // everything below the limit holds less than a millionth each
        found.sort { $0.score > $1.score || $0.score == $1.score && $0.id < $1.id }; if found.count > 512 { found.removeLast(found.count - 512) }
        if let guide, guide.active {
            let all = found; found = all.filter { guide.allows($0.id) }
            if found.isEmpty {                                                                    // nothing likely fits, so look at every token
                var best = (id: Dory.ends.min()!, score: -Float.infinity); for id in 0..<Dory.words where scores[id] > best.score && guide.allows(id) { best = (id, scores[id]) }; found = [best]
            }
        }
        var p = found.map { exp((Double($0.score) - Double(found[0].score)) / heat) }, total = p.reduce(0, +)
        if temperature == 0 { return (found[0].id, p[0] / total) }
        if sampling.topK > 0, p.count > sampling.topK { p.removeLast(p.count - sampling.topK); total = p.reduce(0, +) }
        if sampling.minP > 0 { p = Array(p.prefix { $0 >= sampling.minP }); total = p.reduce(0, +) }
        var before = 0.0, kept = 0; while kept < p.count, before / total < sampling.topP || kept == 0 { before += p[kept]; kept += 1 }     // the likeliest ones that together reach topP
        total = before; p = p[..<kept].map { $0 / total }
        let key = Picker.mix(sampling.seed << 32 &+ UInt64(position)); var best = -Double.infinity, at = 0
        for i in 0..<kept {                                                                      // Gumbel noise: a fair draw from p
            let u = Double(Picker.mix(key &+ UInt64(found[i].id) &* 0x9E37_79B9_7F4A_7C15) >> 11) * 0x1p-53, x = log(p[i]) - log(-log(u + 0x1p-54))
            if x > best { best = x; at = i }
        }
        return (found[at].id, p[at])
    }
    /// At least the best 512 tokens with a score above `limit`; `tops` has the best score of every 512. In prose thousands of tokens are above the limit, and
    /// sorting them all took longer than everything else between two calls. The 512th best of the maxima of small parts is a score that at least 512 tokens
    /// reach, so nothing below it matters.
    private static func likeliest(_ scores: UnsafePointer<Float>, _ tops: [Float], above limit: Float) -> [(id: Int, score: Float)] {
        let part = 64, open = tops.indices.filter { tops[$0] > limit }, n = open.count * 512 / part
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * n) { best in
            for (o, i) in open.enumerated() { for j in 0..<512 / part { vDSP_maxv(scores + i * 512 + j * part, 1, &best[o * 512 / part + j], vDSP_Length(part)) } }
            var low = limit, reach = 0
            for i in 0..<n where best[i] > limit { best[n + reach] = best[i]; reach += 1 }
            if reach > 512 { vDSP_vsort(best.baseAddress! + n, vDSP_Length(reach), -1); low = best[n + 511] }
            var found: [(id: Int, score: Float)] = []; found.reserveCapacity(1024)
            for i in 0..<n where best[i] >= low && best[i] > limit { let id = open[i * part / 512] * 512 + i * part % 512; for j in id..<id + part where scores[j] >= low && scores[j] > limit { found.append((j, scores[j])) } }
            return found
        }
    }
    /// Turns numbers into random-looking ones (splitmix64).
    private static func mix(_ x: UInt64) -> UInt64 {
        var x = x; x = (x ^ x >> 30) &* 0xBF58_476D_1CE4_E5B9; x = (x ^ x >> 27) &* 0x94D0_49BB_1331_11EB; return x ^ x >> 31
    }
}
