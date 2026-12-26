// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation
import Network

/// A request as it came over the network. Header names are in lower case.
struct HTTPRequest: Sendable {
    var method: String, path: String, query: String, headers: [String: String], body = Data()
    func json() throws -> JSON {
        do { let v = try JSON(body); guard case .object = v else { throw APIError(.badRequest, "the body must be a JSON object") }; return v } catch let e as JSON.Mistake { throw APIError(.badRequest, e.localizedDescription) }
    }
}
enum Status: Int, Sendable {
    case ok = 200, noContent = 204, badRequest = 400, unauthorized = 401, forbidden = 403, notFound = 404, notAllowed = 405, tooLarge = 413, headersTooLarge = 431, failed = 500, notImplemented = 501
    var words: String {
        switch self {
        case .ok: "OK"; case .noContent: "No Content"; case .badRequest: "Bad Request"; case .unauthorized: "Unauthorized"; case .forbidden: "Forbidden"; case .notFound: "Not Found"; case .notAllowed: "Method Not Allowed"
        case .tooLarge: "Content Too Large"; case .headersTooLarge: "Request Header Fields Too Large"; case .failed: "Internal Server Error"; case .notImplemented: "Not Implemented"
        }
    }
}
/// What goes wrong with a request. Each API reports it in its own form.
struct APIError: Error { var status: Status, message: String, code: String?; init(_ s: Status, _ m: String, code: String? = nil) { status = s; message = m; self.code = code } }

/// Where an answer goes: all at once, or bit by bit.
protocol Reply: Sendable {
    func send(_ status: Status, _ type: String, _ body: Data, _ headers: [String: String]) async throws
    /// Says that the answer will take time. While there is nothing to say for a while, `idle` is sent, so that the other side goes on waiting. The status is 200 from then on.
    func stream(_ type: String, idle: String)
    /// Sends the head of a stream, unless it was sent while waiting.
    func begin() async throws
    func write(_ s: String) async throws
    func end() async throws
}
extension Reply {
    func send(_ status: Status, _ v: JSON) async throws { try await send(status, "application/json", Data(v.compact.utf8), [:]) }
    func send(_ v: JSON) async throws { try await send(.ok, v) }
}

/// HTTP/1.1 on Apple's Network framework: keep-alive, bodies with a length or in chunks, and answers in chunks.
final class HTTPServer: Sendable {
    typealias Handler = @Sendable (HTTPRequest, Reply) async throws -> Void
    static let mostHeader = 64 << 10, mostBody = 64 << 20
    private let listener: NWListener, handler: Handler, patience: TimeInterval, queue = DispatchQueue(label: "Dory HTTP", attributes: .concurrent)

    /// `patience` is the longest silence while an answer is being made, in seconds.
    init(host: String, port: UInt16, patience: TimeInterval, handler: @escaping Handler) throws {
        guard let p = NWEndpoint.Port(rawValue: port) else { throw DoryError.network("\(port) is not a port") }
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true; let o = NWParameters(tls: nil, tcp: tcp); o.allowLocalEndpointReuse = true
        if host != "0.0.0.0" && host != "::" { o.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: p); listener = try NWListener(using: o) } else { listener = try NWListener(using: o, on: p) }
        self.handler = handler; self.patience = patience
    }
    /// Starts to listen. Returns the port, which the system chose if 0 was asked for.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [handler, queue, patience] c in Task { await Connection(c, queue, patience).serve(handler) } }
        return try await withCheckedThrowingContinuation { done in
            let once = Once(); let l = listener
            l.stateUpdateHandler = { s in
                switch s {
                case .ready: if once.first() { done.resume(returning: l.port?.rawValue ?? 0) }
                case .failed(let e): if once.first() { done.resume(throwing: DoryError.network("cannot listen: \(e.localizedDescription)")) }
                case .waiting(let e): if once.first() { l.cancel(); done.resume(throwing: DoryError.network("cannot listen: \(e.localizedDescription)")) }
                default: break
                }
            }
            l.start(queue: queue)
        }
    }
    func stop() { listener.cancel() }
}
private final class Once: @unchecked Sendable { private let lock = NSLock(); private var used = false; func first() -> Bool { lock.withLock { defer { used = true }; return !used } } }

/// What has arrived on a connection and was not read yet. Knows when the other side has gone, also while an answer is being written.
private actor Inbox {
    private var data = Data(), closed = false, waiting: CheckedContinuation<Void, Never>?, onClose: (@Sendable () -> Void)?
    func arrived(_ d: Data?, end: Bool) -> Int { if let d { data.append(d) }; if end { closed = true; onClose?(); onClose = nil }; waiting?.resume(); waiting = nil; return data.count }
    /// Waits for more than `have` bytes. False if no more will come.
    func more(than have: Int) async -> Bool { while data.count <= have, !closed { await withCheckedContinuation { waiting = $0 } }; return data.count > have }
    func whenClosed(_ f: (@Sendable () -> Void)?) { if closed { f?() } else { onClose = f } }
    var all: Data { data }
    func take(_ n: Int) -> Data { defer { data = Data(data.dropFirst(n)) }; return Data(data.prefix(n)) }
}

private final class Connection: Reply, @unchecked Sendable {
    private let c: NWConnection, inbox = Inbox(), queue: DispatchQueue
    private var chunked = true, keep = true, headOnly = false, extra: [String: String] = [:]          // only changed by the task that serves the connection, before it handles a request
    private let patience: TimeInterval, lock = NSLock()
    private var began = false, spoke = Date(), kind: (type: String, idle: String)?, waiting: Task<Void, Never>?          // behind the lock, as the waiting task uses them too
    init(_ c: NWConnection, _ q: DispatchQueue, _ patience: TimeInterval) { self.c = c; queue = q; self.patience = patience }

    func serve(_ handler: @escaping HTTPServer.Handler) async {
        c.start(queue: queue); receive(); defer { c.cancel() }
        do {
            while keep, let r = try await next() {
                lock.withLock { began = false; kind = nil }; defer { finished() }; headOnly = r.method == "HEAD"; extra = API.cors(r); let inbox = inbox
                do {
                    let work = Task { try await handler(r, self) }; await inbox.whenClosed { work.cancel() }
                    try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                    await inbox.whenClosed(nil)
                } catch let e as APIError { try await send(e.status, ["error": ["message": .string(e.message)]]) }
                if lock.withLock({ began }) { return }               // the answer broke off in the middle
            }
        } catch let e as APIError { keep = false; try? await send(e.status, ["error": ["message": .string(e.message)]]) } catch {}
    }
    private func receive() {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self, inbox] d, _, end, error in
            Task { let n = await inbox.arrived(d, end: end || error != nil); if !end, error == nil, n < HTTPServer.mostBody * 2 { self?.receive() } }
        }
    }

    // MARK: reading

    private func next() async throws -> HTTPRequest? {
        var head: Range<Data.Index>?, all = Data()
        while head == nil {
            guard await inbox.more(than: all.count) else { return nil }
            all = await inbox.all; head = all.range(of: Data("\r\n\r\n".utf8)); if (head?.lowerBound ?? all.count) > HTTPServer.mostHeader { throw APIError(.headersTooLarge, "the headers are too long") }
        }
        let lines = String(decoding: all[..<head!.lowerBound], as: UTF8.self).components(separatedBy: "\r\n"), first = lines[0].split(separator: " ")
        guard first.count == 3, first[2].hasPrefix("HTTP/1.") else { throw APIError(.badRequest, "not an HTTP/1.1 request") }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() { guard let colon = l.firstIndex(of: ":") else { throw APIError(.badRequest, "a header without a colon") }; headers[l[..<colon].lowercased()] = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
        let target = first[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var r = HTTPRequest(method: String(first[0]), path: String(target[0]).removingPercentEncoding ?? String(target[0]), query: target.count > 1 ? String(target[1]) : "", headers: headers)
        _ = await inbox.take(head!.upperBound); chunked = first[2] != "HTTP/1.0"; let wish = headers["connection"]?.lowercased(); keep = wish != "close" && (chunked || wish == "keep-alive")
        let coded = headers["transfer-encoding"]?.lowercased(), length = headers["content-length"]
        if coded != nil && length != nil { throw APIError(.badRequest, "both a length and chunks") }
        if headers["expect"]?.lowercased() == "100-continue", coded != nil || length != nil { try await out { Data("HTTP/1.1 100 Continue\r\n\r\n".utf8) } }
        if let coded { guard coded == "chunked" else { throw APIError(.notImplemented, "unknown transfer encoding") }; r.body = try await chunks() }
        else if let length { guard let n = Int(length), n >= 0 else { throw APIError(.badRequest, "a wrong Content-Length") }; r.body = try await bytes(n) }
        return r
    }
    private func bytes(_ n: Int) async throws -> Data {
        guard n <= HTTPServer.mostBody else { throw APIError(.tooLarge, "the body is larger than \(HTTPServer.mostBody >> 20) MB") }
        while await inbox.all.count < n { guard await inbox.more(than: await inbox.all.count) else { throw APIError(.badRequest, "the body stops early") } }
        return await inbox.take(n)
    }
    private func line() async throws -> String {
        while true {
            let d = await inbox.all; if let e = d.range(of: Data("\r\n".utf8)) { return String(decoding: await inbox.take(e.upperBound).dropLast(2), as: UTF8.self) }
            if d.count > 8192 { throw APIError(.badRequest, "a chunk without a length") }; guard await inbox.more(than: d.count) else { throw APIError(.badRequest, "the body stops early") }
        }
    }
    private func chunks() async throws -> Data {
        var body = Data()
        while true {
            guard let n = Int(try await line().prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces), radix: 16), n >= 0 else { throw APIError(.badRequest, "a chunk without a length") }
            if n == 0 { while try await !line().isEmpty {}; return body }
            guard n <= HTTPServer.mostBody - body.count else { throw APIError(.tooLarge, "the body is larger than \(HTTPServer.mostBody >> 20) MB") }
            body += try await bytes(n); guard try await line().isEmpty else { throw APIError(.badRequest, "a chunk with a wrong length") }
        }
    }

    // MARK: writing

    /// Sends what `make` returns, if anything. Nothing else is sent between the two.
    private func out(_ make: () -> Data?) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            lock.withLock {
                guard let d = make() else { return done.resume() }; spoke = Date()
                c.send(content: d, completion: .contentProcessed { e in if let e { done.resume(throwing: e) } else { done.resume() } })
            }
        }
    }
    private func head(_ status: Status, _ headers: [(String, String)]) -> Data {
        Data(("HTTP/1.1 \(status.rawValue) \(status.words)\r\n" + (headers + extra.map { ($0.key, $0.value) } + [("Connection", keep ? "keep-alive" : "close")]).map { "\($0.0): \($0.1)\r\n" }.joined() + "\r\n").utf8)
    }
    private func chunk(_ s: String) -> Data { let d = Data(s.utf8); return chunked ? Data((String(d.count, radix: 16) + "\r\n").utf8) + d + Data("\r\n".utf8) : d }
    /// The head of a stream if it was not sent yet. Call it with the lock held.
    private func opening() -> Data {
        guard !began, let kind else { return Data() }; if !chunked { keep = false }; began = true
        return head(.ok, [("Content-Type", kind.type), ("Cache-Control", "no-cache"), ("X-Accel-Buffering", "no")] + (chunked ? [("Transfer-Encoding", "chunked")] : []))
    }
    private func finished() { lock.withLock { waiting?.cancel(); waiting = nil; kind = nil } }

    func send(_ status: Status, _ type: String, _ body: Data, _ headers: [String: String]) async throws {
        let late = lock.withLock { () -> String? in if began, let kind { return kind.type }; waiting?.cancel(); waiting = nil; kind = nil; return nil }
        if let late {                                                // too late for a status, as with an error after some of the answer
            let s = String(decoding: body, as: UTF8.self); try await write(late.hasPrefix("text/event-stream") ? "event: error\ndata: \(s)\n\n" : s + "\n"); return try await end()
        }
        try await out { head(status, [("Content-Type", type), ("Content-Length", String(body.count))] + headers.map { ($0.key, $0.value) }) + (headOnly ? Data() : body) }
    }
    func stream(_ type: String, idle: String) {
        lock.withLock {
            kind = (type, idle); spoke = Date(); waiting?.cancel()
            waiting = Task { [weak self, patience] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(patience * 1e9 / 4)); guard let self else { return }
                    do { try await self.out { !Task.isCancelled && self.kind != nil && Date().timeIntervalSince(self.spoke) >= patience ? self.opening() + self.chunk(idle) : nil } } catch { return }
                }
            }
        }
    }
    func begin() async throws { try await out { opening() } }
    func write(_ s: String) async throws { if !s.isEmpty { try await out { chunk(s) } } }
    func end() async throws { finished(); if chunked { try await out { began = false; return Data("0\r\n\r\n".utf8) } } }
}
