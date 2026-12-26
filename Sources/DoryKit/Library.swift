// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import CryptoKit
import Foundation

/// The converted models on this Mac, and how they get there.
public enum Library {
    /// `~/.dory2`, or the folder that the environment variable `DORY2_HOME` names. On iOS a folder of the app.
    public static var home: URL {
        if let p = ProcessInfo.processInfo.environment["DORY2_HOME"], !p.isEmpty { return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true) }
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dory2", isDirectory: true)
        #else
        return URL.applicationSupportDirectory.appendingPathComponent("dory2", isDirectory: true)
        #endif
    }
    /// The folder of a converted model.
    public static func folder(_ w: Weights) -> URL { home.appendingPathComponent("dory2-4b-\(w.rawValue)", isDirectory: true) }
    public static func installed(_ w: Weights) -> Bool { isModel(folder(w)) }
    public static func isModel(_ folder: URL) -> Bool { [ModelFile.name, "tokenizer.json"].allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) } }

    /// The version of NVIDIA's files that this program was tested with, and their checksums.
    public static let repository = Checkpoint.repository, revision = "d6a003a0790b0bf3b9b03a3b3f9e452b4b50d5be"
    static let files: [(name: String, bytes: Int, sha256: String)] = [
        ("config.json", 1843, "7fb26c7c33532b8274c150c00b412e771c2d8cd051cf92dbd269efbda3ee8105"), ("model.safetensors.index.json", 66029, "5af39daa3a27f1f9faa1f59aa29c1780faf7e579b9ccaf734714b713e878c23f"),
        ("tokenizer.json", 17_077_484, "623c34567aebb18582765289fbe23d901c62704d6518d71866e0e58db892b5b7"),
        ("model-00001-of-00002.safetensors", 5_344_557_240, "70f5fb2adc2f8669d6911e2c8c0cc727cd71d9de1add331210d93b37776a04d5"),
        ("model-00002-of-00002.safetensors", 2_887_939_272, "8c114c5b2c4ea0a2b40894339b61589da09624ce678a693e006e6163cd5da478"),
    ]
    public static var downloadBytes: Int { files.reduce(0) { $0 + $1.bytes } }

    public enum Step: Sendable { case downloading(String, done: Int, of: Int), checking(String), converting(Double) }

    /// Downloads NVIDIA's files from Hugging Face, checks them and converts them. An interrupted download goes on where it stopped. Afterwards the
    /// downloaded files are deleted unless `keep` is true.
    public static func install(_ weights: [Weights] = [.bits8], keep: Bool = false, progress: @escaping @Sendable (Step) -> Void = { _ in }) async throws {
        let source = home.appendingPathComponent("download-\(revision.prefix(8))", isDirectory: true); try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for f in files { try await fetch(f, into: source, progress) }
        for w in weights { try convert(source, w, revision: revision, progress) }
        if !keep { try FileManager.default.removeItem(at: source) }
    }
    /// Converts NVIDIA's files in `source` and puts the result where the program finds it.
    public static func convert(_ source: URL, _ w: Weights, to folder: URL? = nil, revision: String = "unknown", _ progress: @escaping @Sendable (Step) -> Void = { _ in }) throws {
        let to = folder ?? Library.folder(w); try Converter.convert(source, to: to, weights: w, revision: revision) { progress(.converting($0)) }
        let words = to.appendingPathComponent("tokenizer.json"); try? FileManager.default.removeItem(at: words); try FileManager.default.copyItem(at: source.appendingPathComponent("tokenizer.json"), to: words)
    }

    private static func fetch(_ f: (name: String, bytes: Int, sha256: String), into folder: URL, _ progress: @escaping @Sendable (Step) -> Void) async throws {
        let done = folder.appendingPathComponent(f.name), part = done.appendingPathExtension("part"), files = FileManager.default; if files.fileExists(atPath: done.path) { return }
        if !files.fileExists(atPath: part.path) { files.createFile(atPath: part.path, contents: nil) }
        let out = try FileHandle(forWritingTo: part); defer { try? out.close() }; var have = Int(try out.seekToEnd()), failures = 0
        if have > f.bytes { try out.truncate(atOffset: 0); have = 0 }
        while have < f.bytes {
            let before = have
            do {
                var ask = URLRequest(url: URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(f.name)")!); if have > 0 { ask.setValue("bytes=\(have)-", forHTTPHeaderField: "Range") }
                for try await chunk in Download.chunks(ask, resuming: have > 0) {
                    guard have + chunk.count <= f.bytes else { throw DoryError.network("\(f.name) is longer than expected") }
                    try out.write(contentsOf: chunk); have += chunk.count; progress(.downloading(f.name, done: have, of: f.bytes))
                }
                if have < f.bytes, have == before { throw DoryError.network("the download of \(f.name) stopped early") }
            } catch let e as URLError where e.code != .cancelled {
                failures = have > before ? 0 : failures + 1; if failures >= 5 { throw DoryError.network("downloading \(f.name) failed: \(e.localizedDescription)") }
                try await Task.sleep(for: .seconds(1 << failures))
            }
        }
        progress(.checking(f.name)); try out.synchronize()
        guard try sha256(part) == f.sha256 else { try? files.removeItem(at: part); throw DoryError.network("\(f.name) was damaged on the way and has been deleted. Please try again") }
        try files.moveItem(at: part, to: done)
    }
    static func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }; var hash = SHA256()
        while try autoreleasepool(invoking: { guard let d = try file.read(upToCount: 1 << 24), !d.isEmpty else { return false }; hash.update(data: d); return true }) {}
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Hands on a download as it comes. `URLSession.bytes` goes byte by byte, which is too slow for 8 GB.
private final class Download: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let out: AsyncThrowingStream<Data, Error>.Continuation, resuming: Bool
    private init(_ out: AsyncThrowingStream<Data, Error>.Continuation, _ resuming: Bool) { self.out = out; self.resuming = resuming }
    static func chunks(_ r: URLRequest, resuming: Bool) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { out in
            let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 60; c.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: c, delegate: Download(out, resuming), delegateQueue: nil), task = session.dataTask(with: r)
            out.onTermination = { _ in task.cancel(); session.finishTasksAndInvalidate() }; task.resume()
        }
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0; if code == (resuming ? 206 : 200) { return completionHandler(.allow) }
        out.finish(throwing: DoryError.network("Hugging Face answered with status \(code)")); completionHandler(.cancel)
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive d: Data) { out.yield(d) }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) { if let e { out.finish(throwing: e) } else { out.finish() } }
}
