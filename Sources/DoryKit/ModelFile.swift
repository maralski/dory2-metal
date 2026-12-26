// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

public enum DoryError: Error, LocalizedError {
    case file(String), gpu(String), text(String), network(String), tooLong(tokens: Int, limit: Int)
    public var errorDescription: String? {
        switch self {
        case .file(let s), .gpu(let s), .text(let s), .network(let s): return s
        case .tooLong(let n, let limit): return "the text has \(n) tokens, but only \(limit) fit, the answer included"
        }
    }
}

/// A file mapped into memory: nothing is copied, and macOS reads each part from disk when it is first used.
final class MappedFile {
    let name: String, base: UnsafeRawPointer, count: Int
    init(_ url: URL) throws {
        name = url.lastPathComponent
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw DoryError.file("cannot open \(url.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 16 else { throw DoryError.file("\(url.path) is empty or cannot be read") }
        count = Int(info.st_size)
        guard let p = mmap(nil, count, PROT_READ, MAP_PRIVATE, fd, 0), p != MAP_FAILED else { throw DoryError.file("cannot map \(url.path): \(String(cString: strerror(errno)))") }
        base = UnsafeRawPointer(p)
    }
    deinit { munmap(UnsafeMutableRawPointer(mutating: base), count) }

    /// `n` bytes from position `at` on. Reports an error if they lie outside the file.
    func bytes(_ at: Int, _ n: Int) throws -> UnsafeRawBufferPointer {
        guard at >= 0, n >= 0, at <= count, n <= count - at else { throw DoryError.file("\(name) is incomplete or damaged: it has \(count) bytes and points beyond its end") }
        return UnsafeRawBufferPointer(start: base + at, count: n)
    }
    func read<T: BitwiseCopyable>(_ at: Int, as: T.Type = T.self) throws -> T { try bytes(at, MemoryLayout<T>.size).loadUnaligned(as: T.self) }
    func floats(_ at: Int, _ n: Int) throws -> [Float] {
        let from = try bytes(at, 4 * n); return [Float](unsafeUninitializedCapacity: n) { out, done in if n > 0 { memcpy(out.baseAddress!, from.baseAddress!, 4 * n) }; done = n }
    }
}

/// A stored matrix, `rows` results from `columns` inputs. With 8 bits, each row has a scale; with 4 bits, every 32 weights have one, of 16 bits.
struct Matrix {
    var rows, columns, bits, at, blocks: Int              // where the weights and the scales of the blocks start in the file
    var scales: [Float]
    var bytes: Int { rows * columns * bits / 8 }
}

/// The converted model: one file, written by `Converter`.
struct ModelFile {
    enum Kind { case delta, attention, mlp }
    /// Goes up when the layout changes. A file with another number has to be converted again.
    static let version = "1", name = "dory2.safetensors", inputLayers = 0..<14, loopLayers = 14..<38, outputLayers = 38..<52
    let tensors: SafeTensors; var file: MappedFile { tensors.file }

    init(_ url: URL) throws {
        tensors = try SafeTensors(url)
        guard let v = tensors.metadata["dory2_format"] else { throw DoryError.file("\(url.path) is not a converted Dory2.0 model. Make one with `dory convert`") }
        guard v == ModelFile.version else { throw DoryError.file("\(url.path) has format \(v), this program reads \(ModelFile.version). Convert the model again with `dory convert`") }
    }
    func kind(_ layer: Int) -> Kind { tensors.entries["layers.\(layer).zv.weight"] != nil ? .delta : tensors.entries["layers.\(layer).q.weight"] != nil ? .attention : .mlp }

    func matrix(_ name: String, _ rows: Int, _ columns: Int) throws -> Matrix {
        if tensors.entries[name + ".blocks"] != nil {
            let w = try tensors.entry(name + ".weight", "U8", [rows, columns / 2]), b = try tensors.entry(name + ".blocks", "F16", [rows, columns / 32])
            return Matrix(rows: rows, columns: columns, bits: 4, at: w.at, blocks: b.at, scales: Array(repeating: 1, count: rows))
        }
        let w = try tensors.entry(name + ".weight", "I8", [rows, columns]); return Matrix(rows: rows, columns: columns, bits: 8, at: w.at, blocks: 0, scales: try tensors.floats(name + ".scale", [rows]))
    }
    func floats(_ name: String, _ shape: [Int]) throws -> [Float] { try tensors.floats(name, shape) }
}
