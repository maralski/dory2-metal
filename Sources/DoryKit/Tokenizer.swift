// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Turns text into the model's tokens and back. Reads the model's own `tokenizer.json` (byte-level BPE).
public final class Tokenizer: @unchecked Sendable {
    private let bytes: [[UInt8]]                                     // what each token stands for
    private let words: [[UInt8]: Int32], special: [String: Int]
    private let merges: [UInt64: (rank: Int32, to: Int32)]           // two tokens next to each other -> when they are joined, and to what
    private let letters: [Int32]                                     // the token of each single byte
    private let longestSpecial: Int
    // The model's rule for cutting text into words. `\s` is written out: ICU's leaves out two characters that the original's has.
    private static let space = "\\t\\n\\u000B\\f\\r\\u0085\\p{Z}", upper = "\\p{Lu}\\p{Lt}\\p{Lm}\\p{Lo}\\p{M}", lower = "\\p{Ll}\\p{Lm}\\p{Lo}\\p{M}"
    private static let pattern = "[^\\r\\n\\p{L}\\p{N}]?[\(upper)]*[\(lower)]+|[^\\r\\n\\p{L}\\p{N}]?[\(upper)]+[\(lower)]*|\\p{N}| ?[^\(space)\\p{L}\\p{N}]+[\\r\\n/]*|[\(space)]*[\\r\\n]+|[\(space)]+(?![^\(space)])|[\(space)]+"
    private let cut: NSRegularExpression

    public init(_ file: URL) throws {
        let json = try Data(contentsOf: file, options: .mappedIfSafe)
        guard let all = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any], let model = all["model"] as? [String: Any], let vocabulary = model["vocab"] as? [String: Int],
              let pairs = model["merges"] as? [[String]], let added = all["added_tokens"] as? [[String: Any]] else { throw DoryError.file("\(file.path) is incomplete or not a tokenizer this program can read") }
        // the file spells each byte as a visible character
        var byte = [UInt32: UInt8](), next: UInt32 = 256
        for b in 0..<256 as Range<UInt32> { if (33...126).contains(b) || (161...172).contains(b) || (174...255).contains(b) { byte[b] = UInt8(b) } else { byte[next] = UInt8(b); next += 1 } }
        func spelled(_ s: String) -> [UInt8] { s.unicodeScalars.compactMap { byte[$0.value] } }
        var bytes = [[UInt8]](repeating: [], count: vocabulary.count), words = [[UInt8]: Int32](minimumCapacity: vocabulary.count), special: [String: Int] = [:]
        for (s, id) in vocabulary { let b = spelled(s); bytes[id] = b; words[b] = Int32(id) }
        for t in added { let s = t["content"] as! String, id = t["id"] as! Int; special[s] = id; bytes[id] = Array(s.utf8) }
        var merges = [UInt64: (rank: Int32, to: Int32)](minimumCapacity: pairs.count)
        for (rank, p) in pairs.enumerated() { let a = spelled(p[0]), b = spelled(p[1]); if let x = words[a], let y = words[b], let to = words[a + b] { merges[Tokenizer.pair(x, y)] = (Int32(rank), to) } }
        self.bytes = bytes; self.words = words; self.special = special; self.merges = merges
        letters = (0..<256).map { words[[UInt8($0)]] ?? 0 }; longestSpecial = special.keys.map(\.utf8.count).max() ?? 0
        cut = try NSRegularExpression(pattern: Tokenizer.pattern)
    }
    private static func pair(_ a: Int32, _ b: Int32) -> UInt64 { UInt64(UInt32(bitPattern: a)) << 32 | UInt64(UInt32(bitPattern: b)) }

    /// The tokens of a text. With `marks`, marks such as `<|im_start|>` in it count as the special tokens they name; otherwise they are ordinary text.
    public func encode(_ text: String, marks: Bool = true) -> [Int] {
        encode([(text, marks)])
    }
    /// The same for a text in parts, some of which may contain marks. Words can span parts.
    func encode(_ parts: [(text: String, marks: Bool)]) -> [Int] {
        var out: [Int] = [], open = ""
        for part in parts {
            guard part.marks else { open += part.text; continue }
            var text = part.text; text.makeContiguousUTF8(); var from = text.startIndex, i = from
            while i < text.endIndex {                                // special tokens all start with < or [
                let c = text.utf8[i]
                if c == 60 || c == 91, let (id, end) = mark(text, i) { plain((open + text[from..<i])[...], &out); open = ""; out.append(id); i = end; from = end } else { i = text.utf8.index(after: i) }
            }
            open += text[from...]
        }
        plain(open[...], &out); return out
    }
    private func mark(_ text: String, _ start: String.Index) -> (Int, String.Index)? {
        var end = start, n = 0, s: [UInt8] = []
        while end < text.endIndex, n < longestSpecial { let c = text.utf8[end]; s.append(c); end = text.utf8.index(after: end); n += 1; if c == 62 || c == 93, let id = special[String(decoding: s, as: UTF8.self)] { return (id, end) } }
        return nil
    }
    private func plain(_ part: Substring, _ out: inout [Int]) {
        guard !part.isEmpty else { return }
        let s = String(part), all = NSRange(s.startIndex..., in: s); var at = 0
        func word(_ r: NSRange) { if r.length > 0, let r = Range(r, in: s) { split(Array(s.utf8[r]), &out) } }
        cut.enumerateMatches(in: s, range: all) { m, _, _ in guard let r = m?.range else { return }; word(NSRange(location: at, length: r.location - at)); word(r); at = r.location + r.length }
        word(NSRange(location: at, length: all.length - at))
    }
    private func split(_ word: [UInt8], _ out: inout [Int]) {
        if let id = words[word] { out.append(Int(id)); return }
        var x = word.map { letters[Int($0)] }
        while x.count > 1 {                                          // join the pair that was learned first, everywhere, until no known pair is left
            var best: (rank: Int32, to: Int32)?, which: UInt64 = 0
            for i in 1..<x.count { let p = Tokenizer.pair(x[i - 1], x[i]); if let m = merges[p], m.rank < best?.rank ?? .max { best = m; which = p } }
            guard let best else { break }
            var n = 0, i = 0; while i < x.count { if i + 1 < x.count, Tokenizer.pair(x[i], x[i + 1]) == which { x[n] = best.to; i += 2 } else { x[n] = x[i]; i += 1 }; n += 1 }
            x.removeLast(x.count - n)
        }
        out += x.map(Int.init)
    }

    /// Tokens below this number are marks, not text.
    static let marks = 1000
    /// The bytes a token stands for. They need not be whole characters.
    func bytes(of token: Int) -> [UInt8] { bytes[token] }
    public func decode(_ tokens: [Int]) -> String { String(decoding: tokens.flatMap { bytes[$0] }, as: UTF8.self) }

    /// Puts tokens together into text as they come. A character can span several tokens; it is held back until it is complete.
    public struct Stream {
        let tokenizer: Tokenizer; private var held: [UInt8] = []
        init(_ t: Tokenizer) { tokenizer = t }
        public mutating func add(_ token: Int) -> String {
            held += tokenizer.bytes[token]; var whole = held.count
            for back in 1...3 where back <= held.count { let b = held[held.count - back]; if b & 0xC0 != 0x80 { if b >= 0xC0, (b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : 2) > back { whole -= back }; break } }
            defer { held.removeFirst(whole) }; return String(decoding: held[..<whole], as: UTF8.self)
        }
        /// What was held back, when nothing follows.
        mutating func rest() -> String { defer { held = [] }; return String(decoding: held, as: UTF8.self) }
    }
    public func stream() -> Stream { Stream(self) }
}
