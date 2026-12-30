// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

/// What answers in a chat: the model, or a stand-in for tests.
public protocol Speaker: Sendable {
    var weights: Weights { get }
    var context: Int { get }
    func respond(to request: Assistant.Request) -> AsyncThrowingStream<Assistant.Output, Error>
}
extension Assistant: Speaker {}

/// A conversation in the terminal. `Talk` decides what is to be seen; this connects it with the keys, the model and the clock.
@MainActor public final class Chat {
    /// Whether the terminal can do it: keys have to come from there, and lines have to be able to change.
    public nonisolated static var isPossible: Bool { isatty(0) == 1 && Terminal.isCapable }
    private enum Input: Sendable { case key(Key?), loaded(any Speaker), failed(Error), piece(Assistant.Output, Int), ended(String?, Int), copied(Bool), tick, draw, look, awake }

    private var talk: Talk, screen = Screen(), model: (any Speaker)?, answer: Task<Void, Never>?, number = 0
    private var drawn = Date.distantPast, resized = Date.distantPast, woken = Date.distantPast, asleep = false, willDraw = false, willTick = false; private let inputs: AsyncStream<Input>, send: AsyncStream<Input>.Continuation
    private init(_ settings: ChatSettings) { talk = Talk(settings); (inputs, send) = AsyncStream.makeStream() }

    /// Returns when the user leaves. The input line is there at once, also while `load` is still busy.
    public static func run(_ settings: ChatSettings, load: @escaping @Sendable () async throws -> any Speaker) async throws { try await Chat(settings).run(load) }
    private func run(_ load: @escaping @Sendable () async throws -> any Speaker) async throws {
        let send = send; Terminal.raw(); defer { Terminal.restore() }; Terminal.listen { send.yield(.key($0)) }
        let signals = Terminal.on([SIGWINCH, SIGCONT, SIGINT, SIGTERM, SIGHUP]) { n in if n == SIGWINCH { send.yield(.look) } else if n == SIGCONT { send.yield(.awake) } else { exit(128 + n) } }; defer { signals.forEach { $0.cancel() } }
        Task { do { send.yield(.loaded(try await load())) } catch { send.yield(.failed(error)) } }
        Terminal.write("\u{1B}]11;?\u{1B}\\"); measure(); draw()                                                     // asks for the colour behind the text
        for await x in inputs {
            measure(); talk.now = Date(); var wishes: [Talk.Wish] = []
            switch x {
            case .key(nil): return leave()
            case .key(let k?): if case .background(let dark) = k.kind { screen.dark = dark } else { wishes = talk.take(.key(k)) }
            case .loaded(let m): model = m; wishes = talk.take(.loaded(m.weights, context: m.context))
            case .failed(let e): leave(); throw e
            case .piece(let p, let n): guard n == number else { continue }; wishes = talk.take(.piece(p)); if isTooSoon(after: drawn, 0.03) { continue }
            case .ended(let error, let n): guard n == number else { continue }; wishes = talk.take(.ended(error: error))
            case .copied(let done): wishes = talk.take(.copied(done))
            case .tick: willTick = false; wishes = talk.take(.tick)
            case .draw: willDraw = false
            case .look: break
            case .awake: if asleep || Date().timeIntervalSince(woken) > 1 { asleep = false; woken = Date(); Terminal.raw(); screen.forget() }
            }
            for w in wishes {
                switch w {
                case .ask: ask()
                case .stop: answer?.cancel(); number += 1                                                             // what still comes from it is of no use
                case .copy(let s): Task.detached { send.yield(.copied(Chat.copy(s))) }
                case .clear: Terminal.write("\u{1B}[2J\u{1B}[H"); screen.forget()
                case .sleep: Terminal.write(screen.show()); Terminal.restore(); asleep = true; kill(0, SIGTSTP); later(0.3, .awake)            // SIGCONT wakes it up. If nobody can do that, macOS does not let it sleep either
                case .leave: return leave()
                }
            }
            // While somebody is changing the size of the window, what is written now would reach the terminal when it has another size already.
            if !asleep, !isTooSoon(after: resized, 0.06) { draw() }; if talk.isBusy, !willTick { willTick = true; later(0.1, .tick) }
        }
    }
    private func ask() {
        number += 1; let n = number, r = talk.request, m = model!, send = send
        answer = Task.detached { do { for try await p in m.respond(to: r) { send.yield(.piece(p, n)) }; send.yield(.ended(nil, n)) } catch { send.yield(.ended(error.localizedDescription, n)) } }
    }
    private func leave() { answer?.cancel(); Terminal.write(screen.show(talk.farewell())) }

    // MARK: - drawing

    private func measure() { let s = Terminal.size; if s != (screen.width, screen.height) { screen.resize(s.width, s.height); resized = Date() }; talk.resize(s.width, s.height) }
    private func draw() { let p = talk.picture(); Terminal.write(screen.show(p.said, p.live, cursor: p.cursor)); drawn = Date() }
    /// Whether to wait with drawing. Then it is done a moment later.
    private func isTooSoon(after last: Date, _ seconds: Double) -> Bool {
        let left = seconds - Date().timeIntervalSince(last); guard left > 0 else { return false }; if !willDraw { willDraw = true; later(left, .draw) }; return true
    }
    private func later(_ seconds: Double, _ x: Input) { let send = send; Task.detached { try? await Task.sleep(nanoseconds: UInt64(1e9 * seconds)); send.yield(x) } }

    private nonisolated static func copy(_ s: String) -> Bool {
        let p = Process(), pipe = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy"); p.standardInput = pipe; p.environment = ["LANG": "en_US.UTF-8"]
        do { try p.run(); try pipe.fileHandleForWriting.write(contentsOf: Data(s.utf8)); try pipe.fileHandleForWriting.close(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }
}
