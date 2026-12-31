// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Accelerate
import Foundation
import Metal

/// Dory2.0-4B on the GPU. Reads text as tokens and scores what comes next.
///
/// A call reads some tokens after the ones that are already part of the text (`seen`). The first `sure` of them are known to be right, the
/// others may be guesses. `keep` then says how many of them count. Nothing has to be read twice, however many that are.
///
/// Not thread-safe: use one instance from one thread or actor at a time.
public final class Dory {
    public static let words = 131_072, largestGuess = 8, promptStep = 32, longStep = 128
    public private(set) var loadSeconds = 0.0
    public private(set) var loops: Int
    /// What the file really holds, whatever its name or its folder says.
    public let weights: Weights
    /// Number of tokens that are part of the text.
    public var seen: Int { full.seen }
    /// GPU time of the last call in seconds.
    public private(set) var gpuSeconds = 0.0

    let gpu: GPU
    private let file: ModelFile, embed: Matrix, stages: [[Layer]], update: GPUMatrix, updateBias: MTLBuffer, lastNorm: MTLBuffer, head: GPUMatrix
    private let settings: MTLBuffer, settingAt: [[Setting]]                       // [loops][run]: the model's fixed inputs for each loop count
    private struct Setting { var gain = 0, shift = 0, gate = 0, agate = 0, seam = 0 }
    private var full: Cursor, sketch: Cursor, context: Int
    private var text: [Int] = [], lastIDs: [Int] = [], snapshots: [Snapshot] = [], asked = 0, stays = 0, next: [Int] = [], parked: [Held] = []             // the tokens read so far, and other texts; see `resume`
    private let quickDrafts: Bool
    private let first, state, stream, input, z, mixed, neurons, flags, list, count, sum, change, adapter, factor, call: MTLBuffer
    let scores: MTLBuffer

    /// Where a reader of the text stands. Its tables hold the first `settled` tokens; the tokens from there to `seen` are gone through again.
    struct Cursor { var memory: [Memory], seen = 0, settled = 0, last = (tokens: 0, sure: 0) }

    /// `model` is the file that `Converter` writes, `dory2.safetensors`. With `quickDrafts`, a copy of the largest matrices with 4-bit weights
    /// is made for the drafts that speed up answers with 2 to 4 loops (see Write.swift): 1 GB more memory for 1 to 12 % more speed. The answers are the same.
    public init(model: URL, loops: Int = 4, quickDrafts: Bool = true) throws {
        precondition((1...4).contains(loops)); let start = Date(), f = try ModelFile(model), g = try GPU(); file = f; gpu = g; self.loops = loops
        embed = try f.matrix("embed", Dory.words, 3072)
        let all = try [ModelFile.inputLayers, ModelFile.loopLayers, ModelFile.outputLayers].map { try $0.map { try Layer($0, of: f, g) } }; stages = all
        weights = all[0].contains { $0.kind == .mlp && $0.ins[0].blocks != nil } ? .bits4 : .bits8; self.quickDrafts = quickDrafts && weights == .bits8        // 4-bit weights serve as they are
        update = try GPUMatrix(try f.matrix("update", 3072, 3072), in: f.file, g, "update"); updateBias = try g.buffer(try f.floats("update_bias", [3072]), "update bias")
        head = try GPUMatrix(try f.matrix("head", Dory.words, 3072), in: f.file, g, "head"); lastNorm = try g.buffer(try f.floats("last_norm", [3072]), "last norm")

        var numbers: [Float] = []
        func setting(_ k: Int, _ i: Int) throws -> Setting {
            let n = i < k ? 24 : 14
            func p(_ name: String, _ shape: [Int]) throws -> Int { let at = 4 * numbers.count; numbers += try f.floats("settings.\(k).\(i).\(name)", shape); return at }
            return Setting(gain: try p("gain", [n, 3072]), shift: try p("shift", [n, 3072]), gate: try p("gate", [n, 3072]), agate: try p("adapter_gate", [n, 256]), seam: i < k ? try p("seam", [5, 3072]) : 0)
        }
        settingAt = [[]] + (try (1...4).map { k in try (0...k).map { try setting(k, $0) } }); settings = try g.buffer(numbers, "settings")
        func b(_ perToken: Int, _ n: String) throws -> MTLBuffer { try g.buffer(4 * perToken * Dory.longStep, n) }
        first = try b(3072, "first"); state = try b(3072, "state"); stream = try b(3072, "stream"); input = try b(3072, "mixer input"); z = try b(3072, "z")
        mixed = try b(3072, "mixed"); neurons = try b(12288, "neurons"); flags = try g.buffer(12288 * Dory.longStep / 8, "active or not"); list = try g.buffer(2 * 12288 * Dory.longStep, "active neurons"); count = try b(1, "numbers of active neurons"); sum = try b(3072, "loop input"); change = try b(3072, "update"); adapter = try b(256, "adapter"); factor = try b(1, "factors"); call = try b(Memory.row / 4, "inputs of a long call")
        scores = try g.buffer(4 * Dory.words * Dory.largestGuess, "scores"); context = 1024
        full = Cursor(memory: try ([all[0]] + Array(repeating: all[1], count: loops) + [all[2]]).map { try Memory($0, context: 1024, g) })
        sketch = Cursor(memory: try all.map { try Memory($0, context: 0, g, tablesOnly: true) })
        try prepareDrafts(); try gpu.compile(try programs())
        loadSeconds = Date().timeIntervalSince(start)
    }

    /// Makes the 4-bit copies for drafts, if they are wanted and used with this number of loops.
    private func prepareDrafts() throws {
        guard quickDrafts, Dory.draftLoops.contains(loops), stages[0][0].coarse == nil else { return }
        let c = gpu.queue.makeCommandBuffer()!; for l in stages.joined() where l.kind != .attention { l.coarse = try l.ins.map { try $0.coarse(gpu, c) } }
        c.commit(); c.waitUntilCompleted(); if let error = c.error { throw DoryError.gpu("preparing the weights for drafts failed: \(error.localizedDescription)") }
    }
    /// Every GPU program that reading and writing can need.
    private func programs() throws -> Set<GPU.Program> {
        var all: Set<GPU.Program> = []; let m = [full.memory[0], full.memory[1], full.memory[full.memory.count - 1]], t = m.map(\.tables)
        func add(_ T: Int, _ sure: Int, _ again: Int, _ rows: Range<Int>, draft: Bool = false) throws { try encode(nil, T: T, sure: sure, loops: 1, memory: m, from: t, into: t, seen: 0, again: again, rows: rows, draft: draft) { all.insert($0) } }
        for T in Array(1...Dory.largestGuess) + [Dory.promptStep] { try add(T, T, 0, 0..<1); for again in 0..<Dory.largestGuess { try add(T, 1, again, 0..<min(T, Dory.largestGuess)) } }
        try add(Dory.longStep, Dory.longStep, 0, 0..<1)
        for again in 0..<Dory.largestGuess { try add(1, 1, again, 0..<1, draft: true) }
        return all
    }

    /// Starts a new text, if wanted with another number of loops.
    public func reset(loops k: Int? = nil) throws {
        if let k { precondition((1...4).contains(k)); loops = k; try prepareDrafts() }; text = []; snapshots = []; next = []
        while full.memory.count < loops + 2 { full.memory.insert(try Memory(stages[1], context: context, gpu), at: full.memory.count - 1) }
        full.memory.forEach { $0.clear() }; full.seen = 0; full.settled = 0
    }

    /// Reads 1 to 8, 32 or 128 tokens, of which 128 have to be sure. Returns the scores of what follows the last sure token or, with `all` (up to 8 tokens), of what follows each of them:
    /// one row of `words` numbers per token. They are valid until the next call. With `all`, none has to be sure: after `keep(0)` the text is the same as before.
    public func read(_ ids: [Int], sure: Int? = nil, all: Bool = false) throws -> UnsafeBufferPointer<Float> { try read(ids, sure: sure ?? ids.count, all: all, score: true) }
    /// Without `score`, nothing is worked out about what follows, and what is returned means nothing.
    private func read(_ ids: [Int], sure: Int, all: Bool, score: Bool) throws -> UnsafeBufferPointer<Float> {
        let T = ids.count; precondition((1...Dory.largestGuess).contains(T) || T == Dory.promptStep || (T == Dory.longStep && sure == T)); precondition((all ? 0...T : 1...T).contains(sure) && (!all || T <= Dory.largestGuess))
        try run(ids, sure: sure, loops: loops, memory: used, from: used.map(\.tables), into: used.map(\.tables), seen: full.seen, again: full.seen - full.settled, rows: !score ? 0..<0 : all ? 0..<T : sure - 1..<sure)
        full.last = (T, sure); lastIDs = ids; return row(0, all ? T : 1)
    }
    /// The first `n` tokens of the last call are now part of the text.
    public func keep(_ n: Int) { precondition(n >= full.last.sure && n <= full.last.tokens); full.settled = full.seen + full.last.sure; full.seen += n; text += lastIDs[..<n] }

    /// Reads the next part of the text, however long, in the largest steps that pay off. Returns the scores of what follows. If the task that calls it
    /// is cancelled, it stops with a `CancellationError`.
    public func read(text ids: [Int]) throws -> UnsafeBufferPointer<Float> { try read(text: ids) { true } }
    /// Stops in the same way as soon as `goOn` says no. What has been read by then counts.
    private func read(text ids: [Int], while goOn: () -> Bool) throws -> UnsafeBufferPointer<Float> {
        precondition(!ids.isEmpty); var at = 0, y = row(0, 1)
        while at < ids.count {
            try Task.checkCancellation(); guard goOn() else { throw CancellationError() }; let left = ids.count - at, step = left >= Dory.longStep ? Dory.longStep : left > 16 ? Dory.promptStep : Dory.largestGuess, sure = min(left, step), T = left > 16 ? step : sure
            y = try read(ids[at..<at + sure] + [Int](repeating: 0, count: T - sure), sure: sure, all: false, score: sure == left); keep(sure); at += sure                  // a call of 32 may end in tokens that do not count
        }
        return y
    }

    // MARK: - going on from an earlier text

    /// The state after the first `position` tokens of the text. The keys and values of these tokens are still in the caches; only the tables of the
    /// gated-delta layers, which every token changes, and the last inputs of these layers have to be kept.
    private struct Snapshot { let position: Int, state: MTLBuffer }
    /// Number of snapshots to keep of a text: 52 MB each with 4 loops, 17 MB with one.
    public var mostSnapshots = 8
    /// Earlier texts that are kept besides the current one, and the memory they may take together: 1.2 GB for 16,000 tokens with 4 loops, 0.5 GB with one.
    /// Programs often switch between conversations, or ask for a title with one loop in the middle of a long one with four. With 0, only the current text is kept.
    public var mostParked = 3, parkedBytes = Int(ProcessInfo.processInfo.physicalMemory / 8)
    /// A text with all that is needed to go on with it. `asked` is the length of its last prompt, `stays` how much of that the next question leaves as it is, `next`
    /// what the next prompt starts with if that is still to be read, and `left` the time when another text took its place.
    private struct Held {
        var full: Cursor, context: Int, text: [Int], snapshots: [Snapshot], loops: Int, asked: Int, stays: Int, next: [Int], left = Date()
        var bytes: Int { full.memory.reduce(0) { $0 + $1.tables.length + ($1.inputs?.length ?? 0) + $1.caches.reduce(0) { $0 + $1.length } } + snapshots.reduce(0) { $0 + $1.state.length } }
        /// How many of the tokens `ids` need not be read again if they go on from here.
        func reach(_ ids: [Int], _ k: Int) -> Int {
            guard k == loops else { return 0 }; var same = 0; let most = min(text.count, ids.count - 1); while same < most, text[same] == ids[same] { same += 1 }
            return full.settled <= same ? same : snapshots.last { $0.position <= same }?.position ?? 0
        }
    }
    private var here: Held {
        get { Held(full: full, context: context, text: text, snapshots: snapshots, loops: loops, asked: asked, stays: stays, next: next) }
        set { full = newValue.full; context = newValue.context; text = newValue.text; snapshots = newValue.snapshots; loops = newValue.loops; asked = newValue.asked; stays = newValue.stays; next = newValue.next }
    }
    /// Leaves the current text for `next`, and keeps it if there is room.
    private func move(to next: Held) {
        var old = here; here = next; guard old.text.count >= 64, mostParked > 0 else { return }
        let all = old.snapshots; if all.count > 4 { old.snapshots = all.indices.filter { $0 == 0 || $0 >= all.count - 3 || all[$0].position == old.stays }.map { all[$0] } }
        guard old.bytes <= parkedBytes else { return }; old.left = Date()
        parked.append(old); while parked.count > mostParked || parked.reduce(0, { $0 + $1.bytes }) > parkedBytes { parked.remove(at: leastMissed()) }
    }
    /// The parked text that is quickest to read again, in the form that its next prompt needs. What another text starts with, too, does not count, and a text counts
    /// half after ten idle minutes, a third after twenty and so on.
    private func leastMissed() -> Int {
        let all = [here] + parked, now = Date()
        func loss(_ i: Int) -> Double { let t = all[i], ids = t.next.isEmpty ? t.text : t.next, known = all.indices.map { $0 == i ? 0 : all[$0].reach(ids + [0], t.loops) }.max()!; return Double(ids.count - known) / (1 + now.timeIntervalSince(t.left) / 600) }
        let losses = parked.indices.map { loss($0 + 1) }; return losses.indices.min { losses[$0] < losses[$1] }!
    }
    /// Whether the text `ids`, which shares `n` tokens with the current one, has its last answer behind them. Then a program has replaced notes that it adds
    /// at the end of every prompt, and nobody will go on with the old version.
    private func hasAnswer(_ ids: [Int], after n: Int) -> Bool {
        let answer = text[min(asked, text.count)...], said = Array((answer.lastIndex(of: OutputParser.thinkEnd).map { answer[($0 + 1)...] } ?? answer).dropFirst(2).prefix(12))
        return said.count >= 4 && ids.indices.dropFirst(n).contains { ids[$0...].starts(with: said) }
    }
    /// An empty text, or one that starts with the first `n` tokens of the current one.
    private func newPlace(loops k: Int, tokens n: Int = 0) throws -> Held {
        var size = 1024; while size < n { size *= 2 }
        let m = try ([stages[0]] + Array(repeating: stages[1], count: k) + [stages[2]]).map { try Memory($0, context: size, gpu) }; m.forEach { $0.clear() }
        if n > 0 {
            let c = gpu.queue.makeCommandBuffer()!, e = c.makeBlitCommandEncoder()!
            for (from, to) in zip(used, m) { for (a, b) in zip(from.caches, to.caches) { e.copy(from: a, sourceOffset: 0, to: b, destinationOffset: 0, size: n * Memory.keep) } }
            e.endEncoding(); c.commit(); c.waitUntilCompleted(); if let error = c.error { throw DoryError.gpu("copying a text failed: \(error.localizedDescription)") }
        }
        return Held(full: Cursor(memory: m), context: size, text: Array(text.prefix(n)), snapshots: snapshots.filter { $0.position <= n }, loops: k, asked: 0, stays: 0, next: [])
    }

    /// Starts a text like `reset`, but keeps what the new text has in common with an earlier one. Returns the number of tokens that need not be read again.
    /// At least one token is left to read. The next question of the conversation will leave the first `stays` tokens as they are.
    func resume(_ ids: [Int], stays: Int, loops k: Int) throws -> Int {
        defer { asked = ids.count; self.stays = stays; next = [] }; var n = here.reach(ids, k)
        if let (i, m) = parked.enumerated().map({ ($0, $1.reach(ids, k)) }).max(by: { $0.1 < $1.1 }), m > n { let p = parked.remove(at: i); move(to: p); n = m }
        guard n > 0 else {
            if text.count < 64 || mostParked == 0 { try reset(loops: k) } else { move(to: try newPlace(loops: k)); try prepareDrafts() }
            return 0
        }
        if n < asked - 256, mostParked > 0, !hasAnswer(ids, after: n) { move(to: try newPlace(loops: k, tokens: n)) }         // another conversation that starts the same: the old one may go on, too
        try goBack(to: n); return n
    }
    /// Forgets all but the first `n` tokens of the text. There has to be a state to go on from, see `reach`.
    private func goBack(to n: Int) throws {
        if n == 0 { return try reset(loops: loops) }
        if full.settled <= n, full.seen > 0 { full.seen = n } else { copy(snapshots.last { $0.position == n }!, restore: true); full.seen = n; full.settled = n }
        text.removeLast(text.count - n); snapshots.removeAll { $0.position > n }; try prepareDrafts()
    }
    /// Whether so much of `ids` is not known from any of the `texts` that one notices how long it takes to read.
    private func takesLong(_ ids: [Int], _ k: Int, _ texts: [Held]) -> Bool { ids.count - texts.map { $0.reach(ids, k) }.max()! > Dory.longStep }
    /// After an answer: `ids` is what the next prompt of the conversation starts with, up to the mark of a message that is not there yet. `readAhead` reads it if that
    /// takes long.
    func expect(_ ids: [Int]) { if takesLong(ids, loops, [here]) { next = ids } }
    /// Reads what the next prompts start with, that of the last conversation first, as long as `idle` says that nobody waits. What has been read by then counts, and
    /// the next call goes on from there.
    func readAhead(while idle: () -> Bool) throws {
        while idle() {
            if next.isEmpty {
                guard let i = parked.lastIndex(where: { !$0.next.isEmpty }) else { return }
                // Not if the question came and got a place of its own, or if no room would be left for the current text
                guard takesLong(parked[i].next, parked[i].loops, [here] + parked), parked.reduce(here.bytes - parked[i].bytes, { $0 + $1.bytes }) <= parkedBytes else { parked[i].next = []; continue }
                move(to: parked.remove(at: i))
            }
            let ids = next, starts = ids.indices.filter { ids[$0] == Dory.messageStart }; try goBack(to: here.reach(ids, loops)); next = []; asked = seen; stays = ids.count - 1; var new = 0
            do { for m in starts.dropFirst().prefix(1) + starts.suffix(3) where m > seen { _ = try read(text: Array(ids[seen..<m]), while: idle); try remember(new: new); new += 1 } }           // the places that `write` remembers
            catch is CancellationError { next = ids; return }
            asked = starts[starts.count - 2]                          // where the last answer starts; see `hasAnswer`
        }
    }
    /// Remembers the state after the tokens read so far, so that a later text can go on from here. The last `new` snapshots belong to the same prompt and stay.
    func remember(new: Int = 0) throws {
        guard mostSnapshots > 0, full.settled == full.seen, full.seen > 0, snapshots.last?.position != full.seen else { return }
        if snapshots.count >= mostSnapshots {                         // give up the one with the smallest gap around it, but never the first
            let p = snapshots.map(\.position) + [full.seen], last = p.count - 1
            func gap(_ i: Int) -> Int { p[i + 1] - p[i - 1] }
            if p.count > 2, let i = (1..<(last - new > 1 ? last - new : last)).min(by: { gap($0) < gap($1) }) { snapshots.remove(at: i) } else { snapshots.removeFirst() }
        }
        let size = used.reduce(0) { $0 + $1.tables.length + 3 * Memory.row * ($1.tables.length / Memory.table) }
        let s = Snapshot(position: full.seen, state: try gpu.buffer(size, "snapshot")); copy(s, restore: false); snapshots.append(s)
    }
    private func copy(_ s: Snapshot, restore: Bool) {
        var at = s.state.contents()
        func move(_ b: MTLBuffer, _ from: Int, _ n: Int) { let live = b.contents() + from; if restore { memcpy(live, at, n) } else { memcpy(at, live, n) }; at += n }
        for m in used {
            move(m.tables, 0, m.tables.length)
            for layer in 0..<m.tables.length / Memory.table { for back in 1...3 { move(m.inputs!, Memory.row * (Memory.ring * layer + (s.position - back + Memory.ring) % Memory.ring), Memory.row) } }
        }
    }

    // MARK: - drafts

    /// Starts a draft where the text ends now. The draft is written by the same weights with one loop, and is only used to guess what the full
    /// model will write. It works with the memory of the full model's last loop: with that it picks the full model's word more often than with
    /// the first loop's, or than a model with one loop does by itself. The entries it adds to the rings and caches lie behind the end of the
    /// text, where the full model writes its own before it reads them; only the tables of the gated-delta layers need a copy.
    func startDraft() { sketch.seen = full.seen; sketch.settled = full.settled }
    /// Reads one more token of the draft and returns the scores of what follows.
    func readDraft(_ id: Int) throws -> UnsafeBufferPointer<Float> {
        let own = sketch.memory.map(\.tables), all = used, memory = [all[0], all[loops], all[loops + 1]]
        try run([id], sure: 1, loops: 1, memory: memory, from: sketch.seen == full.seen ? memory.map(\.tables) : own, into: own, seen: sketch.seen, again: sketch.seen - sketch.settled, rows: 0..<1, draft: true)
        sketch.seen += 1; sketch.settled = sketch.seen; return row(0, 1)
    }

    private var used: [Memory] { [full.memory[0]] + full.memory[1...loops] + [full.memory[full.memory.count - 1]] }
    private func row(_ i: Int, _ n: Int) -> UnsafeBufferPointer<Float> { UnsafeBufferPointer(start: scores.contents().assumingMemoryBound(to: Float.self) + i * Dory.words, count: n * Dory.words) }

    private func run(_ ids: [Int], sure: Int, loops k: Int, memory: [Memory], from: [MTLBuffer], into: [MTLBuffer], seen: Int, again: Int, rows: Range<Int>, draft: Bool = false) throws {
        try makeRoom(seen + ids.count); lookUp(ids)
        let c = gpu.queue.makeCommandBuffer()!, e = c.makeComputeCommandEncoder()!
        try encode(e, T: ids.count, sure: sure, loops: k, memory: memory, from: from, into: into, seen: seen, again: again, rows: rows, draft: draft)
        e.endEncoding(); c.commit(); c.waitUntilCompleted()
        if let error = c.error { text = []; snapshots = []; throw DoryError.gpu("the GPU stopped: \(error.localizedDescription)") }        // nothing to go on from
        gpuSeconds = c.gpuEndTime - c.gpuStartTime
    }
    private func lookUp(_ ids: [Int]) {
        let m = embed, out = first.contents().assumingMemoryBound(to: Float.self), S = ids.count; var x = [Float](repeating: 0, count: 3072)
        for (t, id) in ids.enumerated() {
            precondition(id >= 0 && id < m.rows, "there is no token \(id)"); var s = m.scales[id]
            vDSP_vflt8((file.file.base + m.at + id * 3072).assumingMemoryBound(to: Int8.self), 1, &x, 1, 3072)
            x.withUnsafeBufferPointer { x in for j in 0..<4 { vDSP_vsmul(x.baseAddress! + j, 4, &s, out + t * 4 + j, vDSP_Stride(4 * S), 768) } }
        }
    }
    /// Doubles the memory for keys and values until `tokens` fit. Nothing changes if that fails.
    private func makeRoom(_ tokens: Int) throws {
        guard tokens > context else { return }
        var size = context; while size < tokens { size *= 2 }
        let new = try full.memory.map { try $0.caches.map { _ in try gpu.buffer(size * Memory.keep, "keys and values") } }, c = gpu.queue.makeCommandBuffer()!, e = c.makeBlitCommandEncoder()!
        for (m, x) in zip(full.memory, new) { for (from, to) in zip(m.caches, x) { e.copy(from: from, sourceOffset: 0, to: to, destinationOffset: 0, size: from.length) } }
        e.endEncoding(); c.commit(); c.waitUntilCompleted(); if let error = c.error { throw DoryError.gpu("making room for a longer text failed: \(error.localizedDescription)") }
        for (m, x) in zip(full.memory, new) { m.caches = x }; context = size
    }

    // MARK: - one call

    /// Encodes a whole pass. `memory`, `from` and `into` have one entry per run of a stage: input, each loop, output. The steps run one after the other.
    /// `list` gets the programs that the pass uses; without an encoder nothing else happens.
    private func encode(_ e: MTLComputeCommandEncoder?, T: Int, sure: Int, loops k: Int, memory: [Memory], from: [MTLBuffer], into: [MTLBuffer], seen: Int, again: Int, rows: Range<Int>, draft: Bool, list: ((GPU.Program) -> Void)? = nil) throws {
        let p = Pass(e: e, model: self, S: T, sure: sure, seen: seen, again: again, draft: draft, list: list), o = GPU.Options(S: T)
        for l in stages[0].indices { try p.layer(stages[0], l, first, nil, memory[0], from[0], into[0]) }
        for i in 0..<k {
            let s = settingAt[k][i], old = i == 0 ? first : state
            try p.start("loop_entry", o); p.set(old, 0); p.set(first, 1); p.set(stream, 3); p.set(sum, 4); p.set(settings, 8, s.seam); e?.setThreadgroupMemoryLength(32, index: 0); p.groups(T, 1, 256)
            try p.matrix(update, x: sum, y: change, .stream, fresh: true)
            for l in stages[1].indices { try p.layer(stages[1], l, stream, s, memory[1 + i], from[1 + i], into[1 + i]) }
            try p.start("loop_exit", o); p.set(old, 0); p.set(stream, 1); p.set(change, 2); p.set(state, 3); p.set(updateBias, 5); p.set(settings, 8, s.seam)
            e?.dispatchThreads(MTLSize(width: 768, height: T, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
        for l in stages[2].indices { try p.layer(stages[2], l, state, settingAt[k][k], memory[k + 1], from[k + 1], into[k + 1]) }
        if rows.isEmpty { return }                                                                // nobody asks what follows
        try p.start("norm", o); p.set(state, 2); p.set(input, 4); p.set(lastNorm, 8); e?.setThreadgroupMemoryLength(32, index: 0); p.groups(T, 1, 256)
        try p.matrix(head, x: input, y: scores, .scores, tokens: rows)
    }

    private struct Pass {
        let e: MTLComputeCommandEncoder?, model: Dory, S: Int, sure: Int, seen: Int, again: Int, draft: Bool, list: ((GPU.Program) -> Void)?
        struct Shape { var columns, rows, split, position: UInt32 }
        struct Delta { var position, again, sure: UInt32 }

        /// Chooses the program for the next step. Returns how many threads a group of it may have.
        @discardableResult func start(_ name: String, _ o: GPU.Options) throws -> Int {
            let p = GPU.Program(name: name, options: o); list?(p); guard let e else { return 1024 }
            let program = try model.gpu.program(p); e.setComputePipelineState(program); return program.maxTotalThreadsPerThreadgroup
        }
        func set(_ b: MTLBuffer, _ i: Int, _ at: Int = 0) { e?.setBuffer(b, offset: at, index: i) }
        func set(_ p: Place, _ i: Int) { e?.setBuffer(p.buffer, offset: p.at, index: i) }
        func set<X>(_ x: X, bytes i: Int) { withUnsafeBytes(of: x) { e?.setBytes($0.baseAddress!, length: $0.count, index: i) } }
        func groups(_ x: Int, _ y: Int, _ threads: Int) { e?.dispatchThreadgroups(MTLSize(width: x, height: y, depth: 1), threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1)) }

        /// Multiplies a matrix, or two that share their input, by the tokens of the call (or some of them). `kind` says where the results go (see Kernels.swift).
        func matrix(_ m: GPUMatrix, and other: GPUMatrix? = nil, x: MTLBuffer, y: MTLBuffer, _ kind: GPU.Kind, more: Place? = nil, gate: Int? = nil, fresh: Bool = false, stream: (MTLBuffer, gain: Int, shift: Int)? = nil, tokens: Range<Int>? = nil) throws {
            let n = tokens?.count ?? S, few = m.rows == 256, whole = n >= 32 && !few, T = whole ? min(n, 64) : min(n, 8), R = few ? 1 : 4, rows = m.rows + (other?.rows ?? 0)      // few rows: spread them over more threads
            try start(whole ? "blocks" : "matrix", GPU.Options(T: T, S: S, R: whole ? 4 : R, gate: gate != nil, kind: kind, fresh: fresh, four: m.blocks != nil))
            set(m.weights, 0); set(m.scales, 1); set(x, 2, 8 * (tokens?.lowerBound ?? 0)); set(y, [.input, .adapter, .joined].contains(kind) ? 4 : 3)
            if let b = m.blocks { set(b, 15) }
            if let other { set(other.weights, 11); set(other.scales, 12); if let b = other.blocks { set(b, 16) } }
            if let more { set(more, kind == .attention ? 4 : 13) }
            if kind == .neurons { set(model.flags, 14) }; if kind == .delta, S > Dory.promptStep { set(model.call, 17) }
            if let gate { set(model.settings, 5, gate) }
            if let stream { set(stream.0, 6); set(model.factor, 7); set(model.settings, 8, stream.gain); set(model.settings, 9, stream.shift) }
            set(Shape(columns: UInt32(m.columns), rows: UInt32(rows), split: UInt32(m.rows), position: UInt32(seen)), bytes: 10)
            if whole { groups(rows / 32, n / T, 2 * T) } else { groups(rows / (R * 8), n / T, 256) }
        }

        /// One layer: x += gate * mixer(normalised x). The input stage has no settings.
        func layer(_ stage: [Layer], _ i: Int, _ x: MTLBuffer, _ s: Setting?, _ memory: Memory, _ from: MTLBuffer, _ into: MTLBuffer) throws {
            let l = stage[i], ins = draft ? l.coarse ?? l.ins : l.ins, m = model, h = m.input, row = 4 * 3072 * i, gate = s.map { $0.gate + row }, T = min(S, 8)
            if let s {
                let d = l.adapterDown!, u = l.adapterUp!, gain = s.gain + row, shift = s.shift + row, agate = s.agate + 4 * 256 * i
                if S >= Dory.promptStep {
                    try start("norm", GPU.Options(S: S, kind: .input)); set(x, 2); set(h, 4); set(m.settings, 8, gain); set(m.settings, 9, shift); e?.setThreadgroupMemoryLength(32, index: 0); groups(S, 1, 256)
                    try matrix(d, x: h, y: m.adapter, .adapter, gate: agate); try matrix(u, x: m.adapter, y: h, .joined)
                } else {
                try start("enter", GPU.Options(T: T, S: S, R: 1)); set(d.weights, 0); set(d.scales, 1); set(x, 2); set(m.adapter, 4); set(m.settings, 5, agate); set(m.factor, 7); set(m.settings, 8, gain); set(m.settings, 9, shift)
                groups(32, S / T, 256)
                try matrix(u, x: m.adapter, y: h, .input, stream: (x, gain, shift))
                }
            } else { try start("norm", GPU.Options(S: S)); set(x, 2); set(h, 4); set(l.norm!, 8); e?.setThreadgroupMemoryLength(32, index: 0); groups(S, 1, 256) }
            let same = stage[..<i].reduce(0) { $0 + ($1.kind == l.kind ? 1 : 0) }                  // which layer of its kind this is
            switch l.kind {
            case .delta:
                let ring = Place(memory.inputs!, Memory.row * Memory.ring * same)
                try matrix(ins[0], and: ins[1], x: h, y: m.z, .delta, more: ring)
                let M = [1, 2, 4, 8].first { $0 >= min(8, max(again + sure, S - sure)) }!
                try start("delta", GPU.Options(S: S, M: M)); set(from, 0, Memory.table * same); set(into, 1, Memory.table * same); set(m.neurons, 3); set(ring, 13); if S > Dory.promptStep { set(m.call, 17) }; set(l.taps!, 6); set(l.rate!, 7); set(l.bias!, 8)
                set(Delta(position: UInt32(seen), again: UInt32(again), sure: UInt32(sure)), bytes: 10)
                e?.setThreadgroupMemoryLength(8192, index: 0); e?.setThreadgroupMemoryLength(4096, index: 1); e?.setThreadgroupMemoryLength(4096, index: 2); e?.setThreadgroupMemoryLength(3072, index: 3); groups(96, 1, 128)
                try start("finish", GPU.Options(S: S)); set(m.neurons, 3); set(m.z, 5); set(l.gain!, 9); set(m.mixed, 4); groups(8, S, 32)
                try matrix(l.out, x: m.mixed, y: x, .stream, gate: gate)
            case .attention:
                let cache = Place(memory.caches[same])
                try matrix(ins[0], and: ins[1], x: h, y: m.z, .attention, more: cache)
                try start(S > 2 ? "attention8" : "attention", GPU.Options(S: S)); set(m.z, 0); set(cache, 1); set(m.mixed, 4); set(UInt32(seen), bytes: 10)
                e?.setThreadgroupMemoryLength(S > 2 ? 16384 : 8192, index: 0); e?.setThreadgroupMemoryLength(S > 2 ? 512 : 128, index: 1); if S > 2 { groups(24, (S + 7) / 8, 256) } else { groups(24, S, 512) }
                try matrix(l.out, x: m.mixed, y: x, .stream, gate: gate)
            case .mlp:
                try matrix(ins[0], x: h, y: m.neurons, .neurons)
                let G = S == 2 || S >= 32 ? 2 : 1                                                 // tokens that share a list of active neurons
                try start("gather", GPU.Options(T: G, S: S)); set(m.flags, 2); set(m.list, 3); set(m.count, 4); e?.setThreadgroupMemoryLength(48, index: 0); groups(S / G, 1, 384)
                let n = min(try start("active", GPU.Options(T: G, S: S, gate: gate != nil)) / 32, 32); set(l.out.weights, 0); set(l.out.scales, 1); set(m.neurons, 2); set(x, 3); set(m.list, 4); set(m.count, 6); if let gate { set(m.settings, 5, gate) }
                e?.setThreadgroupMemoryLength(16 * 32 * n * G, index: 0); groups(24, S / G, 32 * n)
            }
        }
    }
}
