// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

/// The terminal that this program runs in: its size, what is written to it, and its keys one by one.
enum Terminal {
    /// Whether lines can be changed once they are there. Otherwise text can only be added.
    static var isCapable: Bool { let t = ProcessInfo.processInfo.environment["TERM"] ?? ""; return isatty(1) == 1 && !t.isEmpty && t != "dumb" }
    static var size: (width: Int, height: Int) { var w = winsize(); return ioctl(1, TIOCGWINSZ, &w) == 0 && w.ws_col > 0 && w.ws_row > 0 ? (Int(w.ws_col), Int(w.ws_row)) : (80, 24) }
    static func write(_ s: String) {
        let b = Array(s.utf8); var n = 0
        while n < b.count { let k = b.withUnsafeBytes { Darwin.write(1, $0.baseAddress! + n, b.count - n) }; if k > 0 { n += k } else if errno == EAGAIN { usleep(1000) } else if errno != EINTR { return } }
    }

    private nonisolated(unsafe) static var before: termios?
    /// Keys come at once and are not shown, and Control-C is a key like any other. Pasted text comes with marks around it.
    static func raw() {
        var t = termios(); guard tcgetattr(0, &t) == 0 else { return }; if before == nil { before = t; atexit { Terminal.restore() } }
        t.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG | IEXTEN); t.c_iflag &= ~tcflag_t(IXON | ICRNL | INLCR | IGNCR | ISTRIP | BRKINT); withUnsafeMutableBytes(of: &t.c_cc) { $0[Int(VMIN)] = 1; $0[Int(VTIME)] = 0 }
        tcsetattr(0, TCSADRAIN, &t); write("\u{1B}[?2004h")
    }
    /// As it was before. What the terminal may still answer is thrown away, so that it does not end up in the shell.
    static func restore() { guard var t = before else { return }; before = nil; write("\u{1B}[?2004l\u{1B}[?25h\u{1B}[0m"); tcsetattr(0, TCSAFLUSH, &t) }

    /// Reads keys on a thread of its own. Nil means that there will be no more.
    static func listen(_ send: @escaping @Sendable (Key?) -> Void) {
        Thread {
            var keyboard = Keyboard(), buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                // select, as poll does not work with every terminal on macOS
                var ready = fd_set(), wait = timeval(tv_sec: 0, tv_usec: 30_000); ready.fds_bits.0 = 1; let n = keyboard.isWaiting ? select(1, &ready, nil, nil, &wait) : select(1, &ready, nil, nil, nil)
                if n == 0 { keyboard.idle().forEach(send); continue }; if n < 0 { if errno == EINTR { continue }; break }
                let got = read(0, &buffer, buffer.count); if got > 0 { keyboard.read(buffer[..<got]).forEach(send) } else if got == 0 || errno != EINTR && errno != EAGAIN { break }
            }
            send(nil)
        }.start()
    }
    /// Calls `f` after a signal, in place of what usually happens then.
    static func on(_ signals: [Int32], _ f: @escaping @Sendable (Int32) -> Void) -> [DispatchSourceSignal] {
        signals.map { n in if n != SIGWINCH, n != SIGCONT { signal(n, SIG_IGN) }; let s = DispatchSource.makeSignalSource(signal: n, queue: .global()); s.setEventHandler { f(n) }; s.resume(); return s }
    }
}

/// A single answer on standard output, with its Markdown shown as it should look. For a question without a chat around it.
public struct Printer {
    /// Not if the output goes to a file or to another program: that gets what the model wrote.
    public static var isUseful: Bool { Terminal.isCapable }
    private var screen = Screen(), markdown = Markdown(width: 80), drawn = Date.distantPast
    public init() { measure() }
    public mutating func add(_ s: String) { markdown.add(s); if Date().timeIntervalSince(drawn) > 0.02 { draw() } }
    public mutating func end() { markdown.end(); draw() }
    private mutating func measure() { let s = Terminal.size; if s != (screen.width, screen.height) { screen.resize(s.width, s.height) }; markdown.width = s.width }
    private mutating func draw() {
        measure(); let said = markdown.finished(); var n = 0; let open = Array(markdown.open().reversed().prefix { n += $0.rows(screen.width); return n < screen.height }.reversed())
        Terminal.write(screen.show(said, open, cursor: open.last.map { (open.count - 1, $0.columns) })); drawn = Date()
    }
}
/// How fast an answer was and what wrote it, in a line of text. In color it is for a terminal, and takes a second line if the first one is full.
public func statistics(_ a: Answer, _ w: Weights, inColor: Bool) -> String { listed(statistics(a, w), inColor ? Terminal.size.width : .max).map { inColor ? Screen().text($0) : $0.string }.joined(separator: "\n") }
