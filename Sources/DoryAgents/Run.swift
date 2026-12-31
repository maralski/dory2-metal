// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

/// Runs a program at the terminal, with this one in the background, until it ends. Returns its status, as a shell would.
///
/// It is started without `Process`, which would put it into a process group of its own: it could then not read from the terminal.
/// - Parameter files: the open files that it gets, by number. All others are closed for it, among them the model's and the server's connections.
public func run(_ program: URL, _ arguments: [String], environment: [String: String], files given: [Int32] = [0, 1, 2]) async throws -> Int32 {
    // What the terminal sends reaches both programs: after Control-C, Control-\ and Control-Z, and when one in the background wants to read or write. It is meant for the agent.
    // If it stops, this program notices and stops itself; stopped by the same signal, it would do so a second time after `fg`. Whoever ends this program from elsewhere means both.
    let keys = [SIGINT, SIGQUIT, SIGTSTP, SIGTTIN, SIGTTOU], ends = [SIGTERM, SIGHUP]; for s in keys { signal(s, SIG_IGN) }; defer { for s in keys + ends { signal(s, SIG_DFL) } }
    var attributes: posix_spawnattr_t?, files: posix_spawn_file_actions_t?, usual = sigset_t(), none = sigset_t(), pid: pid_t = 0
    posix_spawnattr_init(&attributes); posix_spawn_file_actions_init(&files); defer { posix_spawnattr_destroy(&attributes); posix_spawn_file_actions_destroy(&files) }
    sigemptyset(&usual); sigemptyset(&none); for s in keys + ends { sigaddset(&usual, s) }
    posix_spawnattr_setsigdefault(&attributes, &usual); posix_spawnattr_setsigmask(&attributes, &none)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
    for f in given where fcntl(f, F_GETFD) >= 0 { posix_spawn_file_actions_addinherit_np(&files, f) }
    let words = ([program.lastPathComponent] + arguments).map { strdup($0) } + [nil], variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]; defer { for p in words + variables { free(p) } }
    let problem = posix_spawn(&pid, program.path, &files, &attributes, words, variables); guard problem == 0 else { throw DoryError.file("cannot start \(program.path): \(String(cString: strerror(problem)))") }
    let child = pid, passedOn = ends.map { s in signal(s, SIG_IGN); let x = DispatchSource.makeSignalSource(signal: s, queue: .global()); x.setEventHandler { kill(child, s) }; x.resume(); return x }; defer { passedOn.forEach { $0.cancel() } }
    return await withCheckedContinuation { done in
        Thread.detachNewThread {
            var status: Int32 = 0
            while waitpid(child, &status, WUNTRACED) < 0 && errno == EINTR || status & 0x7F == 0x7F {
                // Control-Z stopped it. This program stops as well, so that the shell comes back. With `fg` both go on.
                if status & 0x7F == 0x7F { status = 0; kill(getpid(), SIGSTOP); kill(child, SIGCONT) }
            }
            done.resume(returning: status & 0x7F == 0 ? status >> 8 & 0xFF : 128 + status & 0x7F)
        }
    }
}

/// The open files that whoever started this program meant for the next one, too, by number: the usual three, and one for each `<(...)` of a shell.
public func openFiles() -> [Int32] { (0..<256).filter { let f = fcntl($0, F_GETFD); return f >= 0 && f & FD_CLOEXEC == 0 } }

/// Whether a program mentions an option when it is asked for help.
public func mentions(_ program: URL, _ option: String) -> Bool {
    let p = Process(), out = Pipe(); p.executableURL = program; p.arguments = ["--help"]; p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = out
    guard (try? p.run()) != nil else { return false }
    let late = DispatchWorkItem { p.terminate() }; DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: late); defer { late.cancel() }
    return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).contains(option)
}
