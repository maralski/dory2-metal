// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A `.safetensors` file, mapped into memory. NVIDIA publishes the model in this format, and the converted model uses it too.
struct SafeTensors {
    struct Entry { var type: String, shape: [Int], at: Int, bytes: Int; var count: Int { shape.reduce(1, *) } }
    let file: MappedFile, entries: [String: Entry], metadata: [String: String]

    init(_ url: URL) throws {
        file = try MappedFile(url)
        let bad = DoryError.file("\(url.path) is incomplete or not a .safetensors file")
        let length = Int(clamping: try file.read(0, as: UInt64.self)), start = 8 + length
        guard length > 1, length < 100_000_000, start <= file.count,
              let header = try? JSONSerialization.jsonObject(with: Data(try file.bytes(8, length))) as? [String: Any] else { throw bad }
        var entries: [String: Entry] = [:]
        for (name, value) in header where name != "__metadata__" {
            guard let v = value as? [String: Any], let type = v["dtype"] as? String, let shape = v["shape"] as? [Int], let place = v["data_offsets"] as? [Int], place.count == 2,
                  let size = SafeTensors.bytes[type], place[0] >= 0, place[1] >= place[0], place[1] <= file.count - start,
                  shape.allSatisfy({ $0 >= 0 }), shape.reduce(1, { $0.multipliedReportingOverflow(by: $1).partialValue }) * size == place[1] - place[0] else { throw bad }
            entries[name] = Entry(type: type, shape: shape, at: start + place[0], bytes: place[1] - place[0])
        }
        self.entries = entries; metadata = header["__metadata__"] as? [String: String] ?? [:]
    }
    static let bytes = ["F32": 4, "BF16": 2, "F16": 2, "I8": 1, "U8": 1]

    func entry(_ name: String, _ type: String, _ shape: [Int]) throws -> Entry {
        guard let e = entries[name] else { throw DoryError.file("\(file.name) lacks \(name)") }
        guard e.type == type, e.shape == shape else { throw DoryError.file("\(file.name): \(name) is \(e.type) \(e.shape), expected \(type) \(shape)") }
        return e
    }
    func floats(_ name: String, _ shape: [Int]) throws -> [Float] { let e = try entry(name, "F32", shape); return try file.floats(e.at, e.count) }

    /// A tensor to be written. `fill` gets zeroed memory of the right size.
    struct Part { var name: String, type: String, shape: [Int], fill: (UnsafeMutableRawBufferPointer) throws -> Void
        var bytes: Int { shape.reduce(1, *) * SafeTensors.bytes[type]! }
    }
    /// Writes the parts one after the other, so that only one of them is in memory at a time. The file appears under its name once it is complete.
    /// The data starts at a multiple of 16,384 bytes, a page of memory: with the large matrices first, the GPU can use each where it lies.
    static func write(_ parts: [Part], metadata: [String: String], to url: URL, progress: (Double) -> Void = { _ in }) throws {
        var header: [String: Any] = ["__metadata__": metadata], at = 0
        for p in parts { header[p.name] = ["dtype": p.type, "shape": p.shape, "data_offsets": [at, at + p.bytes]] as [String: Any]; at += p.bytes }
        let total = at; var json = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys, .withoutEscapingSlashes])
        json.append(Data(repeating: 32, count: 16384 - (8 + json.count) % 16384))
        let part = url.appendingPathExtension("part"), fd = open(part.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw DoryError.file("cannot write \(part.path): \(String(cString: strerror(errno)))") }
        var finished = false; defer { if !finished { close(fd); unlink(part.path) } }
        func put(_ b: UnsafeRawBufferPointer) throws {
            var done = 0
            while done < b.count {
                let n = Darwin.write(fd, b.baseAddress! + done, min(b.count - done, 1 << 30))
                guard n > 0 else { if n < 0, errno == EINTR { continue }; throw DoryError.file("cannot write \(part.path): \(String(cString: strerror(errno)))") }
                done += n
            }
        }
        try withUnsafeBytes(of: UInt64(json.count).littleEndian) { try put($0) }; try json.withUnsafeBytes { try put($0) }
        var written = 0
        for p in parts {
            let b = UnsafeMutableRawBufferPointer.allocate(byteCount: max(p.bytes, 1), alignment: 16384); defer { b.deallocate() }
            memset(b.baseAddress!, 0, b.count); try p.fill(b); try put(UnsafeRawBufferPointer(rebasing: b[..<p.bytes]))
            written += p.bytes; progress(Double(written) / Double(max(total, 1)))
        }
        guard fsync(fd) == 0, close(fd) == 0 else { finished = true; unlink(part.path); throw DoryError.file("cannot finish \(part.path): \(String(cString: strerror(errno)))") }
        finished = true
        guard rename(part.path, url.path) == 0 else { throw DoryError.file("cannot rename \(part.path): \(String(cString: strerror(errno)))") }
    }
}
