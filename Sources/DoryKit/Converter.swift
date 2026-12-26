// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Which weights to use: 8 bits for all matrices, or 4 bits for the largest ones.
public enum Weights: String, CaseIterable, Sendable { case bits8 = "8bit", bits4 = "4bit" }

/// Turns NVIDIA's checkpoint (16-bit, two `.safetensors` files) into the one file that the GPU code reads.
///
/// - Matrices get 8-bit weights, with one scale per row. The 4-bit version stores the largest ones (the first matrix of every MLP and of every
///   gated-delta layer) with 4 bits and a scale for every 32 weights.
/// - Matrices that share their input are stored as one. The second matrix of an MLP is stored by neuron, because only the active neurons are read.
/// - The values that tell a layer which loop it is in depend only on the loop count, so they are worked out here, for 1 to 4 loops.
public enum Converter {
    /// `source` is the folder with NVIDIA's files, `folder` the one that gets the converted model. Takes about 10 GB of memory traffic but little memory.
    public static func convert(_ source: URL, to folder: URL, weights: Weights = .bits8, revision: String = "unknown", progress: @escaping (Double) -> Void = { _ in }) throws {
        let checkpoint = try Checkpoint(source); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var large: [SafeTensors.Part] = [], small: [SafeTensors.Part] = []

        func matrix(_ name: String, _ sources: [String], _ columns: Int, four: Bool = false) throws {
            let from = try sources.map { try checkpoint.half($0 + ".weight") }, rows = from.reduce(0) { $0 + $1.shape[0] }
            guard from.allSatisfy({ $0.shape.count == 2 && $0.shape[1] == columns }) else { throw DoryError.file("the checkpoint's \(name) has an unexpected shape") }
            if four, weights == .bits4 {
                var blocks = [Float16](repeating: 1, count: rows * columns / 32)
                large.append(.init(name: name + ".weight", type: "U8", shape: [rows, columns / 2]) { out in
                    blocks.withUnsafeMutableBufferPointer { b in inRows(from) { row, x in Quantizer.four(x, out.baseAddress! + row * columns / 2, b.baseAddress! + row * columns / 32) } }
                })
                large.append(.init(name: name + ".blocks", type: "F16", shape: [rows, columns / 32]) { out in blocks.withUnsafeBytes { out.copyMemory(from: $0) }; blocks = [] })
            } else {
                var scales = [Float](repeating: 1, count: rows)
                large.append(.init(name: name + ".weight", type: "I8", shape: [rows, columns]) { out in
                    scales.withUnsafeMutableBufferPointer { s in inRows(from) { row, x in s[row] = Quantizer.eight(x, out.baseAddress! + row * columns) } }
                })
                small.append(.init(name: name + ".scale", type: "F32", shape: [rows]) { out in scales.withUnsafeBytes { out.copyMemory(from: $0) } })
            }
        }
        /// 3072 x 12288, stored as 12288 x 3072. The scales still belong to the 3072 results.
        func byNeuron(_ name: String, _ source: String) throws {
            let from = try checkpoint.half(source + ".weight"), results = 3072, neurons = 12288; var scales = [Float](repeating: 1, count: results)
            guard from.shape == [results, neurons] else { throw DoryError.file("the checkpoint's \(source) has an unexpected shape") }
            large.append(.init(name: name + ".weight", type: "I8", shape: [neurons, results]) { out in
                let plain = UnsafeMutableRawPointer.allocate(byteCount: results * neurons, alignment: 16384); defer { plain.deallocate() }
                scales.withUnsafeMutableBufferPointer { s in inRows([from]) { row, x in s[row] = Quantizer.eight(x, plain + row * neurons) } }
                let a = plain.assumingMemoryBound(to: Int8.self), b = out.baseAddress!.assumingMemoryBound(to: Int8.self), edge = 64
                DispatchQueue.concurrentPerform(iterations: neurons / edge) { block in
                    for r0 in stride(from: 0, to: results, by: edge) { for n in block * edge..<(block + 1) * edge { for r in r0..<r0 + edge { b[n * results + r] = a[r * neurons + n] } } }
                }
            })
            small.append(.init(name: name + ".scale", type: "F32", shape: [results]) { out in scales.withUnsafeBytes { out.copyMemory(from: $0) } })
        }
        func constant(_ name: String, _ shape: [Int], _ values: @escaping () throws -> [Float]) {
            small.append(.init(name: name, type: "F32", shape: shape) { out in
                let x = try values(); guard 4 * x.count == out.count else { throw DoryError.file("\(name) has \(x.count) values, expected \(shape)") }
                x.withUnsafeBytes { out.copyMemory(from: $0) }
            })
        }

        try matrix("embed", ["model.embed_tokens"], 3072); try matrix("head", ["lm_head"], 3072); try matrix("update", ["model.state_update.proj"], 3072)
        for i in 0..<52 {
            let from = "model.layers.\(i)", mixer = from + ".mixer", to = "layers.\(i)"
            switch checkpoint.kinds[i] {
            case "linear_attention":
                try matrix(to + ".zv", ["z", "v"].map { "\(mixer).\($0)_proj" }, 3072, four: true); try matrix(to + ".kqba", ["k", "q", "b", "a"].map { "\(mixer).\($0)_proj" }, 3072, four: true); try matrix(to + ".out", [mixer + ".out_proj"], 3072)
                constant(to + ".taps", [4, 11264]) { let w = try checkpoint.floats(mixer + ".conv1d.weight", [11264, 1, 4]); return (0..<4).flatMap { j in (0..<11264).map { w[$0 * 4 + j] } } }
                constant(to + ".rate", [96]) { try checkpoint.floats(mixer + ".A_log", [96]).map { -exp($0) } }
                constant(to + ".bias", [96]) { try checkpoint.floats(mixer + ".dt_bias", [96]) }
                constant(to + ".gain", [3072]) { try checkpoint.floats(mixer + ".norm.weight", [3072]) }
            case "full_attention":
                try matrix(to + ".q", [mixer + ".q_proj"], 3072); try matrix(to + ".kv", ["k", "v"].map { "\(mixer).\($0)_proj" }, 3072); try matrix(to + ".out", [mixer + ".o_proj"], 3072)
            case "mlp": try matrix(to + ".up", [mixer + ".up_proj"], 3072, four: true); try byNeuron(to + ".down", mixer + ".down_proj")
            case let other: throw DoryError.file("the checkpoint has a layer of the unknown kind \(other)")
            }
            if ModelFile.inputLayers.contains(i) { constant(to + ".norm", [3072]) { try checkpoint.floats(from + ".norm.weight", [3072]) } }
            else { try matrix(to + ".adapter_down", [from + ".loop_conditioning.down_proj"], 3072); try matrix(to + ".adapter_up", [from + ".loop_conditioning.up_proj"], 256) }
        }
        constant("update_bias", [3072]) { try checkpoint.floats("model.state_update.proj.bias", [3072]) }
        constant("last_norm", [3072]) { try checkpoint.floats("model.norm_f.weight", [3072]) }
        let settings = try LoopSettings(checkpoint)
        for loops in 1...4 { for run in 0...loops {
            let v = settings.values(loops: loops, run: run)
            for (name, shape, x) in v { constant("settings.\(loops).\(run).\(name)", shape) { x } }
        } }

        // The large matrices are multiples of a page of memory long, so each starts at one if they come first. What is not goes to the end.
        let page = 16384, all = large.filter { $0.bytes % page == 0 } + large.filter { $0.bytes % page != 0 } + small
        try SafeTensors.write(all, metadata: ["dory2_format": ModelFile.version, "weights": weights.rawValue, "source": Checkpoint.repository, "revision": revision, "license": "OpenMDW-1.1"], to: folder.appendingPathComponent(ModelFile.name), progress: progress)
    }

    /// Calls `each` for every row of the matrices put one below the other, on all processor cores.
    private static func inRows(_ matrices: [Checkpoint.Half], _ each: (Int, UnsafeBufferPointer<Float>) -> Void) {
        var first = 0
        for m in matrices {
            let columns = m.shape[1], step = 32, rows = m.shape[0], start = first
            DispatchQueue.concurrentPerform(iterations: (rows + step - 1) / step) { chunk in
                withUnsafeTemporaryAllocation(of: Float.self, capacity: columns) { x in
                    for r in chunk * step..<min((chunk + 1) * step, rows) { m.expand(r * columns, into: x); each(start + r, UnsafeBufferPointer(x)) }
                }
            }
            first += rows
        }
    }
}

/// NVIDIA's files, by NVIDIA's names.
struct Checkpoint {
    static let repository = "nvidia/NVIDIA-Nemotron-Labs-Dory2.0-4B-BF16"
    /// Numbers with 16 bits: the upper half of a 32-bit one.
    struct Half {
        let from: UnsafeRawPointer, shape: [Int], file: MappedFile
        func expand(_ at: Int, into x: UnsafeMutableBufferPointer<Float>) { let p = from + 2 * at; for i in x.indices { x[i] = Float(bitPattern: UInt32(p.loadUnaligned(fromByteOffset: 2 * i, as: UInt16.self)) << 16) } }
    }
    let kinds: [String]; private let files: [String: SafeTensors], place: [String: String]

    init(_ folder: URL) throws {
        func json(_ name: String) throws -> [String: Any] {
            guard let x = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(name))) as? [String: Any] else { throw DoryError.file("\(name) is damaged") }; return x
        }
        let config = try json("config.json"), sizes = ["hidden_size": 3072, "vocab_size": 131_072, "intermediate_size": 12288, "num_hidden_layers": 52, "num_attention_heads": 24, "num_key_value_heads": 8, "head_dim": 128, "linear_num_value_heads": 96, "linear_value_head_dim": 32,
            "linear_num_key_heads": 8, "linear_key_head_dim": 64, "linear_conv_kernel_dim": 4, "linear_num_householder": 3, "n_input_layers": 14, "n_recurrent_layers": 24, "n_output_layers": 14, "loop_conditioning_hidden_size": 256, "loop_conditioning_max_loops": 4, "loop_adapter_rank": 256]
        guard config["model_type"] as? String == "dory2", let k = config["layer_types"] as? [String], k.count == 52 else { throw DoryError.file("\(folder.path) does not hold a Dory2.0 checkpoint") }
        for (name, want) in sizes where config[name] as? Int != want { throw DoryError.file("this program only runs Dory2.0-4B: \(name) is \(config[name] ?? "missing"), expected \(want)") }
        kinds = k
        guard let map = try json("model.safetensors.index.json")["weight_map"] as? [String: String] else { throw DoryError.file("model.safetensors.index.json is damaged") }; place = map
        var files: [String: SafeTensors] = [:]
        for f in Set(map.values) { guard !f.contains("/") else { throw DoryError.file("model.safetensors.index.json points outside its folder") }; files[f] = try SafeTensors(folder.appendingPathComponent(f)) }
        self.files = files
    }
    func half(_ name: String) throws -> Half {
        guard let f = place[name].flatMap({ files[$0] }), let e = f.entries[name], e.type == "BF16" else { throw DoryError.file("the checkpoint lacks \(name), or stores it in another form than BF16") }
        return Half(from: f.file.base + e.at, shape: e.shape, file: f.file)
    }
    func floats(_ name: String, _ shape: [Int]) throws -> [Float] {
        let h = try half(name); guard h.shape == shape else { throw DoryError.file("the checkpoint's \(name) is \(h.shape), expected \(shape)") }
        return [Float](unsafeUninitializedCapacity: shape.reduce(1, *)) { x, n in n = x.count; h.expand(0, into: x) }
    }
}

enum Quantizer {
    /// Rounds a row to -127...127 steps of the returned size.
    static func eight(_ x: UnsafeBufferPointer<Float>, _ out: UnsafeMutableRawPointer) -> Float {
        let y = out.assumingMemoryBound(to: Int8.self); var top: Float = 0; for v in x { top = max(top, abs(v)) }
        guard top > 0 else { memset(out, 0, x.count); return 1 }
        let scale = top / 127
        for i in x.indices { y[i] = Int8(max(-127, min(127, (x[i] / scale).rounded(.toNearestOrEven)))) }
        return scale
    }
    /// Rounds every 32 weights to -8...7 steps, two to a byte, the first in the lower half. Of 40 step sizes it takes the one that comes closest.
    static func four(_ x: UnsafeBufferPointer<Float>, _ out: UnsafeMutableRawPointer, _ scales: UnsafeMutablePointer<Float16>) {
        let y = out.assumingMemoryBound(to: UInt8.self); typealias V = SIMD8<Float>; let low = V(repeating: -8), high = V(repeating: 7)
        for b in 0..<x.count / 32 {
            let p = UnsafeRawPointer(x.baseAddress! + b * 32), v = (0..<4).map { p.loadUnaligned(fromByteOffset: 32 * $0, as: V.self) }, v0 = v[0], v1 = v[1], v2 = v[2], v3 = v[3]
            var top: Float = 0; for i in b * 32..<b * 32 + 32 { top = max(top, abs(x[i])) }
            func steps(_ s: Float) -> (V, V, V, V) { func r(_ v: V) -> V { pointwiseMin(pointwiseMax((v * s).rounded(.toNearestOrEven), low), high) }; return (r(v0), r(v1), r(v2), r(v3)) }
            var step: Float = 0, scale: Float = 1
            if top > 0 {
                var best: Float = -1
                for i in 0..<40 {
                    let s = (i % 2 == 0 ? 1 : -1) * (6.5 + 0.25 * Float(i / 2)) / top, r = steps(s)
                    let a = v0 * r.0 + v1 * r.1 + v2 * r.2 + v3 * r.3, c = r.0 * r.0 + r.1 * r.1 + r.2 * r.2 + r.3 * r.3
                    let vr = (a.lowHalf + a.highHalf).sum(), rr = (c.lowHalf + c.highHalf).sum(), good = rr > 0 ? vr * vr / rr : 0
                    if good > best { best = good; step = s; scale = vr / rr }
                }
            }
            scales[b] = Float16(scale); let r = steps(step)
            for (k, q) in [r.0, r.1, r.2, r.3].enumerated() { for i in 0..<4 { y[b * 16 + k * 4 + i] = UInt8(truncatingIfNeeded: Int(q[2 * i]) & 15 | (Int(q[2 * i + 1]) & 15) << 4) } }
        }
    }
}

/// The loop conditioning. A small network turns "loop i of k" into a gain, a shift and a gate for every layer, and into the weights with which a loop
/// starts and ends.
struct LoopSettings {
    private struct Linear {
        let w: [Float], b: [Float], rows: Int
        init(_ c: Checkpoint, _ name: String, _ rows: Int, _ columns: Int) throws { w = try c.floats(name + ".weight", [rows, columns]); b = try c.floats(name + ".bias", [rows]); self.rows = rows }
        func callAsFunction(_ x: [Float]) -> [Float] { (0..<rows).map { r in var a = b[r]; let at = r * x.count; for i in x.indices { a += w[at + i] * x[i] }; return a } }
    }
    private let first, second: Linear, seams: [String: Linear], entryNorm: [Float], alpha: [Float]
    private let layers: [(norm: [Float], gain: Linear, shift: Linear, gate: Linear, adapter: Linear)]

    init(_ c: Checkpoint) throws {
        first = try Linear(c, "model.loop_conditioner.mlp.0", 256, 512); second = try Linear(c, "model.loop_conditioner.mlp.2", 256, 256)
        var s: [String: Linear] = [:]; for n in ["entry_gamma", "entry_beta", "input_mix", "exit_gate"] { s[n] = try Linear(c, "model.loop_seam." + n, 3072, 256) }; seams = s
        entryNorm = try c.floats("model.loop_seam.entry_norm.weight", [3072]); alpha = try c.floats("model.state_update.base_alpha_raw", [3072]).map { log1p(exp($0)) }
        layers = try (14..<52).map { i in
            let p = "model.layers.\(i)", q = p + ".loop_conditioning."
            return (try c.floats(p + ".norm.weight", [3072]), try Linear(c, q + "gamma_head", 3072, 256), try Linear(c, q + "beta_head", 3072, 256), try Linear(c, q + "gate_head", 3072, 256), try Linear(c, q + "adapter_gate", 256, 256))
        }
    }
    /// The values for one run: loop `run` of `loops`, counted from 0, or the output layers if `run` is `loops`. The five rows of `seam` weigh the
    /// normalised state, a constant, the input stage's result, how far the loop moves the state, and the plain state, which only the first loop uses.
    func values(loops: Int, run: Int) -> [(name: String, shape: [Int], x: [Float])] {
        func wave(_ v: Float) -> [Float] { let f = (0..<128).map { exp(-log(Float(100)) * Float($0) / 128) * 100 * v }; return f.map { cos($0) } + f.map { sin($0) } }
        let c = second(first(wave(min(Float(run + 1) / Float(loops), 1)) + wave(Float(loops) / 4)).map { $0 / (1 + exp(-$0)) }), loop = run < loops
        let mine = Array(loop ? layers[0..<24] : layers[24..<38]), n = mine.count
        var out: [(String, [Int], [Float])] = [
            ("gain", [n, 3072], mine.flatMap { l in zip(l.norm, l.gain(c)).map { $0 * (1 + $1) } }), ("shift", [n, 3072], mine.flatMap { $0.shift(c) }),
            ("gate", [n, 3072], mine.flatMap { $0.gate(c).map { 1 + $0 } }), ("adapter_gate", [n, 256], mine.flatMap { $0.adapter(c) })]
        if loop {
            let on: Float = run > 0 ? 1 : 0, gamma = seams["entry_gamma"]!(c), beta = seams["entry_beta"]!(c), mix = seams["input_mix"]!(c), exit = seams["exit_gate"]!(c)
            var x: [Float] = zip(entryNorm, gamma).map { on * $0 * (1 + $1) }; x += beta.map { on * $0 }; x += mix.map { on * $0 }; x += zip(exit, alpha).map { (1 - on + $0) * $1 }; x += [Float](repeating: 1 - on, count: 3072)
            out.append(("seam", [5, 3072], x))
        }
        return out
    }
}
