// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

let help = """
Measures speed and accuracy, for work on the engine itself. Uses the model that `dory pull` installed.

    dory-check time LOOPS [TOKENS]                     milliseconds per call with 1 to 8, 32 and 128 tokens, after TOKENS tokens of text (default 256)
    dory-check answers LOOPS [N] < TASKS               writes answers of up to N tokens (default 400) and reports the speed; TASKS has one JSON object per line:
                                                       {"name": "...", "question": "...", "think": true}
    dory-check accuracy LOOPS TEXT.json EXACT.npy [N]  compares the scores with the exact ones that Verification/reference_model.py makes, reading N tokens per call:
                                                       1 (default), 8, 32, "prompt": the prompt at once, then one by one, or 128: the first 128 at once, then one by one

Further words, at the end: 4bit (the 4-bit weights), no-guess, no-draft (guesses are only looked up), small (without 4-bit copies for drafts)
"""
func stop(_ why: String) -> Never { FileHandle.standardError.write(Data((why + "\n").utf8)); exit(1) }
var a = Array(CommandLine.arguments.dropFirst()); func has(_ word: String) -> Bool { let n = a.count; a.removeAll { $0 == word }; return a.count < n }
let bits4 = has("4bit"), guess = !has("no-guess"), draft = !has("no-draft"), small = has("small")
guard a.count >= 2, let loops = Int(a[1]), (1...4).contains(loops) else { stop(help) }
let folder = Library.folder(bits4 ? .bits4 : .bits8); guard Library.isModel(folder) else { stop("There is no model in \(folder.path). Get it with `dory pull`") }
func json(_ path: URL) throws -> [[String: Any]] { guard let x = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [[String: Any]] else { stop("\(path.path) is not a list of texts") }; return x }
func middle(_ x: [Double]) -> Double { x.sorted()[x.count / 2] }

let m = try Dory(model: folder.appendingPathComponent("dory2.safetensors"), loops: loops, quickDrafts: a[0] == "answers" && guess && draft && !small)
FileHandle.standardError.write(Data(String(format: "loaded in %.2f s\n", m.loadSeconds).utf8))

switch a[0] {
case "time":
    let text = (0..<4096).map { ($0 * 7919 + 1000) % 100_000 }, context = a.count > 2 ? Int(a[2]) ?? 256 : 256, sizes = Array(1...8) + [32, 128]
    func next(_ n: Int) -> [Int] { (0..<n).map { text[(m.seen + $0) % text.count] } }
    try m.reset(); while m.seen < context { let n = min(32, context - m.seen); _ = try m.read(text: next(n)) }
    var wall: [Int: [Double]] = [:], gpu: [Int: [Double]] = [:]
    for _ in 0..<12 { for n in sizes { for _ in 0..<3 {                 // the sizes take turns, so that other programs disturb all of them alike
        let start = Date(), all = n <= 8; _ = try m.read(next(n), sure: all ? 1 : n, all: all); m.keep(all ? 1 : n); wall[n, default: []].append(1e3 * Date().timeIntervalSince(start)); gpu[n, default: []].append(1e3 * m.gpuSeconds)
    } } }
    print("\(loops) loops, \(bits4 ? "4" : "8")-bit, after \(context) to \(m.seen) tokens")
    for n in sizes { print(String(format: "%3d tokens per call: %6.2f ms, of which GPU %6.2f; best %6.2f", n, middle(wall[n]!), middle(gpu[n]!), wall[n]!.min()!)) }

case "answers":
    let words = try Tokenizer(folder.appendingPathComponent("tokenizer.json")); var tokens = 0, seconds = 0.0
    while let line = readLine() {
        guard let x = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let question = x["question"] as? String else { stop("not a task: \(line)") }
        let r = try m.write(after: words.encode(Prompt([Message(.user, question)], think: x["think"] as? Bool ?? true)), limit: a.count > 2 ? Int(a[2]) ?? 400 : 400, guess: guess, draft: draft ? nil : false, reuse: false)
        tokens += r.tokens.count - 1; seconds += r.seconds; let calls = r.calls, tried = r.drafted
        print(String(format: "%@: %d tokens at %.1f per second; prompt %d tokens in %.2f s; %d calls, %d with a draft, %d looked up; %d of %d drafted tokens right", x["name"] as? String ?? "", r.tokens.count, r.tokensPerSecond, r.promptTokens, r.promptSeconds, calls.plain + calls.draft + calls.lookup, calls.draft, calls.lookup, r.right.draft, tried)); fflush(stdout)
    }
    if seconds > 0 { print(String(format: "all: %.1f tokens per second", Double(tokens) / seconds)) }

case "accuracy":
    guard a.count > 3 else { stop(help) }
    let texts = try json(URL(fileURLWithPath: a[2])), file = try Data(contentsOf: URL(fileURLWithPath: a[3]), options: .alwaysMapped), start = 10 + Int(file[8]) + 256 * Int(file[9])
    let mode = a.count > 4 ? a[4] : "1", size = mode == "128" ? 1 : Int(mode) ?? 1; guard mode == "prompt" || (1...8).contains(size) || size == 32 else { stop(help) }
    var far: [Double] = [], same = 0, mine = 0.0, exact = 0.0, words = 0, at = 0
    func chances(_ n: Int, _ score: (Int) -> Double) -> (log: [Double], best: Int) {
        let y = (0..<n).map(score), top = y.max()!, z = log(y.reduce(0) { $0 + exp($1 - top) }); return (y.map { $0 - top - z }, y.firstIndex(of: top)!)
    }
    for x in texts {
        let ids = x["ids"] as! [Int], prompt = x["prompt"] as! Int; try m.reset()
        func add(_ y: UnsafePointer<Float>, after i: Int) {
            let got = chances(Dory.words) { Double(y[$0]) }, want = file.withUnsafeBytes { b in let row = start + 2 * Dory.words * (at + i); return chances(Dory.words) { Double(b.loadUnaligned(fromByteOffset: row + 2 * $0, as: Float16.self)) } }
            far.append(zip(want.log, got.log).reduce(0) { $0 + exp($1.0) * ($1.0 - $1.1) }); if want.best == got.best { same += 1 }
            if i + 1 < ids.count, i + 1 >= prompt { exact -= want.log[ids[i + 1]]; mine -= got.log[ids[i + 1]]; words += 1 }
        }
        if mode == "prompt" || mode == "128" { let n = mode == "128" ? min(128, ids.count) : prompt; add(try m.read(text: Array(ids[..<n])).baseAddress!, after: n - 1) }
        while ids.count - m.seen >= size {
            let i = m.seen, y = try m.read(Array(ids[i..<i + size]), all: size <= 8); m.keep(size)
            if size <= 8 { for r in 0..<size { add(y.baseAddress! + r * Dory.words, after: i + r) } } else { add(y.baseAddress!, after: i + size - 1) }
        }
        at += ids.count
    }
    print(String(format: "%d loops, %@, %@ per call: divergence %.4f (median %.5f), same first choice %.1f%%, loss %.4f (exact %.4f), %d positions", loops, bits4 ? "4-bit" : "8-bit", mode, far.reduce(0, +) / Double(far.count), middle(far), 100 * Double(same) / Double(far.count), mine / Double(words), exact / Double(words), far.count))
default: stop(help)
}
