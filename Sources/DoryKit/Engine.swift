// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation
import Metal

/// The GPU, and the kernels compiled for it. Each combination of options becomes a program of its own.
final class GPU {
    /// See the function constants at the top of Kernels.swift.
    struct Options: Hashable { var T = 1, S = 1, R = 4, gate = false, kind = Kind.stream, fresh = false, M = 1, four = false }
    enum Kind: UInt32 { case stream, input, neurons, scores, delta, attention, adapter, joined }
    struct Program: Hashable { var name: String, options = Options() }
    let device: MTLDevice, queue: MTLCommandQueue
    private let library: MTLLibrary
    private var programs: [Program: MTLComputePipelineState] = [:]

    init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw DoryError.gpu("this device has no Metal GPU") }
        guard d.supportsFamily(.apple7) else { throw DoryError.gpu("an Apple GPU of the M1 / A14 generation or newer is needed") }
        device = d; queue = q; library = try d.makeLibrary(source: kernelSource, options: nil)
    }
    func program(_ p: Program) throws -> MTLComputePipelineState {
        if let done = programs[p] { return done }
        let new = try compile(p); programs[p] = new; return new
    }
    /// Compiles programs before they are needed, several at a time. macOS and iOS remember them, so this takes time only once.
    func compile(_ wanted: Set<Program>) throws {
        let all = wanted.filter { programs[$0] == nil }, list = Array(all), lock = NSLock(); var done: [Program: MTLComputePipelineState] = [:], failed: Error?
        DispatchQueue.concurrentPerform(iterations: list.count) { i in
            let new = Result { try compile(list[i]) }; lock.lock(); defer { lock.unlock() }
            switch new { case .success(let p): done[list[i]] = p; case .failure(let e): failed = e }
        }
        if let failed { throw failed }; programs.merge(done) { old, _ in old }
    }
    private func compile(_ p: Program) throws -> MTLComputePipelineState {
        let c = MTLFunctionConstantValues(), o = p.options; var n = [UInt32(o.T), UInt32(o.S), UInt32(o.R), o.kind.rawValue, UInt32(o.M)], yes = [o.gate, o.fresh, o.four]
        for (i, at) in [0, 1, 2, 4, 6].enumerated() { c.setConstantValue(&n[i], type: .uint, index: at) }
        for (i, at) in [3, 5, 7].enumerated() { c.setConstantValue(&yes[i], type: .bool, index: at) }
        let new = try device.makeComputePipelineState(function: library.makeFunction(name: p.name, constantValues: c))
        let threads = ["attention": 512, "gather": 384][p.name] ?? 256                           // in one group; how many a GPU allows depends on the program
        guard new.threadExecutionWidth == 32, new.maxTotalThreadsPerThreadgroup >= threads else { throw DoryError.gpu("this GPU cannot run \(p.name): it allows \(new.maxTotalThreadsPerThreadgroup) threads in SIMD groups of \(new.threadExecutionWidth)") }
        return new
    }
    func buffer(_ bytes: Int, _ label: String) throws -> MTLBuffer {
        guard let b = device.makeBuffer(length: max(bytes, 16), options: .storageModeShared) else { throw DoryError.gpu("not enough memory for \(label) (\(bytes / 1_000_000) MB)") }
        b.label = label; return b
    }
    func buffer(_ x: [Float], _ label: String) throws -> MTLBuffer { let b = try buffer(4 * x.count, label); x.withUnsafeBytes { b.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }; return b }
}

/// A place in a buffer.
struct Place { var buffer: MTLBuffer, at = 0; init(_ b: MTLBuffer, _ at: Int = 0) { buffer = b; self.at = at } }

/// A stored matrix on the GPU. The weights stay in the mapped file.
struct GPUMatrix {
    var weights: Place, scales: Place, blocks: Place?, rows: Int, columns: Int         // `blocks`: the scales of every 32 weights, if they have 4 bits
    init(_ m: Matrix, in file: MappedFile, _ gpu: GPU, _ label: String) throws {
        func mapped(_ at: Int, _ bytes: Int) throws -> Place {
            let page = Int(getpagesize()), start = at / page * page, length = (at + bytes - start + page - 1) / page * page
            guard let b = gpu.device.makeBuffer(bytesNoCopy: UnsafeMutableRawPointer(mutating: file.base + start), length: length, options: .storageModeShared, deallocator: { [file] _, _ in _ = file }) else { throw DoryError.gpu("the GPU cannot use the mapped file \(file.name)") }
            b.label = label; return Place(b, at - start)
        }
        weights = try mapped(m.at, m.bytes); scales = Place(try gpu.buffer(m.scales, label + " scales")); rows = m.rows; columns = m.columns
        if m.bits == 4 { blocks = try mapped(m.blocks, m.rows * m.columns / 16) }
    }
    /// A copy with 4-bit weights, filled when `c` has run.
    func coarse(_ gpu: GPU, _ c: MTLCommandBuffer) throws -> GPUMatrix {
        var new = self; let n = rows * columns, e = c.makeComputeCommandEncoder()!; new.weights = Place(try gpu.buffer(n / 2, "4-bit weights")); let b = Place(try gpu.buffer(n / 16, "4-bit scales")); new.blocks = b
        e.setComputePipelineState(try gpu.program(GPU.Program(name: "coarse"))); e.setBuffer(weights.buffer, offset: weights.at, index: 0); e.setBuffer(new.weights.buffer, offset: 0, index: 3); e.setBuffer(b.buffer, offset: 0, index: 15)
        e.dispatchThreadgroups(MTLSize(width: n / 32, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)); e.endEncoding(); return new
    }
}

final class Layer {
    let kind: ModelFile.Kind, adapterDown: GPUMatrix?, adapterUp: GPUMatrix?, norm: MTLBuffer?
    let ins: [GPUMatrix]                            // delta: z v and k q b a      attention: q and k v      MLP: up
    var coarse: [GPUMatrix]?                        // `ins` with 4-bit weights, for drafts
    let out: GPUMatrix                              // the matrix whose result is added to the stream; for an MLP stored by neuron
    let taps, rate, bias, gain: MTLBuffer?          // delta only
    init(_ i: Int, of f: ModelFile, _ gpu: GPU) throws {
        let p = "layers.\(i)."
        func m(_ n: String, _ rows: Int, _ columns: Int) throws -> GPUMatrix { try GPUMatrix(try f.matrix(p + n, rows, columns), in: f.file, gpu, p + n) }
        func c(_ n: String, _ shape: [Int]) throws -> MTLBuffer { try gpu.buffer(try f.floats(p + n, shape), p + n) }
        let input = ModelFile.inputLayers.contains(i); kind = f.kind(i)
        adapterDown = input ? nil : try m("adapter_down", 256, 3072); adapterUp = input ? nil : try m("adapter_up", 3072, 256); norm = input ? try c("norm", [3072]) : nil
        switch kind {
        case .delta: ins = [try m("zv", 12288, 3072), try m("kqba", 2432, 3072)]; out = try m("out", 3072, 3072)
        case .attention: ins = [try m("q", 3072, 3072), try m("kv", 2048, 3072)]; out = try m("out", 3072, 3072)
        case .mlp: ins = [try m("up", 12288, 3072)]
            let w = try f.tensors.entry(p + "down.weight", "I8", [12288, 3072]); out = try GPUMatrix(Matrix(rows: 3072, columns: 12288, bits: 8, at: w.at, blocks: 0, scales: try f.floats(p + "down.scale", [3072])), in: f.file, gpu, p + "down")
        }
        let delta = kind == .delta; taps = delta ? try c("taps", [4, 11264]) : nil; rate = delta ? try c("rate", [96]) : nil; bias = delta ? try c("bias", [96]) : nil; gain = delta ? try c("gain", [3072]) : nil
    }
}

/// What one run of a stage remembers of the text: a table per gated-delta layer, the last inputs of these layers, and the keys and values
/// of the attention layers. There is one for the input stage, one per loop and one for the output stage.
final class Memory {
    static let ring = 48, table = 4 * 96 * 64 * 32, row = 4 * 11648, keep = 2 * 2048      // tokens in the ring; bytes per table, per ring entry, per cached token
    let tables: MTLBuffer, inputs: MTLBuffer?; var caches: [MTLBuffer]
    init(_ layers: [Layer], context: Int, _ gpu: GPU, tablesOnly: Bool = false) throws {
        let g = layers.filter { $0.kind == .delta }.count, a = layers.filter { $0.kind == .attention }.count
        tables = try gpu.buffer(g * Memory.table, "tables"); inputs = tablesOnly ? nil : try gpu.buffer(g * Memory.ring * Memory.row, "last inputs")
        caches = tablesOnly ? [] : try (0..<a).map { _ in try gpu.buffer(context * Memory.keep, "keys and values") }
    }
    func clear() { memset(tables.contents(), 0, tables.length); if let i = inputs { memset(i.contents(), 0, i.length) } }
}
