// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryAgents
import DoryKit
import DoryServer
import DoryTerminal
import Foundation

let help = """
dory runs NVIDIA Nemotron-Labs Dory2.0-4B on the GPU of this Mac.

    dory pull                     download the model from Hugging Face (8.2 GB) and convert it (4 GB stay)
    dory "Why is the sky blue?"   answer a question; `-` stands for text from standard input
    dory chat                     have a conversation. `?` lists the keys, `/` the commands
    dory launch AGENT             start a coding agent with the model: opencode, pi, claude, codex and others. `dory launch` lists them
    dory serve                    start an API server for programs that know OpenAI, Anthropic or Ollama
    dory bench                    measure the speed on this Mac
    dory info                     show what is installed
    dory convert FOLDER           convert a copy of the original model that is already here

Model
    --loops N         1 to 4 passes through the middle of the model for each word. More is slower and better (default 4)
    --weights W       8bit (default) or 4bit, which saves memory and loses some accuracy
    --model FOLDER    use the model in this folder
    --context N       most tokens for a conversation and its answer (default 65536, at most 262144)
    --small           use 1 to 3 GB less memory; writes up to 12 % slower, and remembers one conversation instead of four

Answers
    --no-think        answer at once, without reasoning first
    --brief           keep the reasoning short. Also for `dory serve`, for programs that do not say how much the model should reason
    --think-limit N   most tokens of reasoning before the model has to answer; 0 sets no limit (default 32768). Also for `dory serve`,
                      where the model then reasons in short answers, too
    --hide-thinking   do not show the reasoning (it goes to standard error, the answer to standard output)
    --system TEXT     instructions for the whole conversation
    --max-tokens N    longest answer, reasoning included. With less than 2048 the model answers at once, unless --brief or --think-limit is given
    --temperature T   0 always takes the likeliest word (default 1). Also for `dory serve`, for programs that do not set it, such as pi
    --top-p P         choose among the likeliest words that together have this probability (default 0.95). Also for `dory serve`
    --seed N          the same seed gives the same answer
    --schema FILE     answer with JSON that follows this JSON Schema; `json` allows any JSON object
    --plain           do not turn Markdown into bold text, lists and tables, and chat without an input line. This is always so for a file or a pipe
    --stats           show the speed afterwards, and what the answer was made with

Server
    --host H          address to listen on (default 127.0.0.1, which only this Mac can reach)
    --port N          (default 8427)
    --api-key KEY     ask programs for this key; the variable DORY_API_KEY does the same
    --alias NAME      a further name for the model, for programs with a fixed one; may be repeated
    --allow-origin O  let web pages from this address use the server; may be repeated
    --quiet           do not list the requests

launch, for example `dory launch --loops 2 pi "Write tests for parser.py"`
    What stands after the agent's name goes to the agent. Before it can stand the options under "Model", --brief, --think-limit, --temperature, --top-p,
    --api-key and --quiet.
    A conversation may have 131072 tokens here if the Mac has at least 32 GB of memory. The agent's own settings are not changed, and the server ends with
    it. If one is running at port 8427 already, the agent uses that, unless there are options for the model.
    --port N          use the server that is running at this port
    --show            print the command and the settings, and start nothing

pull
    --weights W       8bit, 4bit or both
    --keep            keep the original files

Models are in ~/.dory2, or in the folder that the variable DORY2_HOME names. So are the questions of `dory chat`, in the file `history`; one that begins with
a space is not kept.
"""

func say(_ s: String, end: String = "\n") { FileHandle.standardError.write(Data((s + end).utf8)) }
func fail(_ s: String) -> Never { say("dory: " + s); exit(1) }
func gb(_ n: Int) -> String { String(format: "%.1f GB", Double(n) / 1e9) }

// MARK: - the words after `dory`

var words = Array(CommandLine.arguments.dropFirst()), plain: [String] = []
nonisolated(unsafe) var given: [String: [String]] = [:]
let withValue: Set = ["--loops", "--weights", "--model", "--context", "--system", "--max-tokens", "--think-limit", "--temperature", "--top-p", "--seed", "--schema", "--host", "--port", "--api-key", "--alias", "--allow-origin"]
let without: Set = ["--small", "--no-think", "--brief", "--hide-thinking", "--stats", "--quiet", "--keep", "--plain", "--no-guess", "--show", "--help", "--version"]
while !words.isEmpty {
    var w = words.removeFirst()
    if w == "--" { plain += words; break }
    if w == "-h" { w = "--help" }
    guard w.hasPrefix("--") else { plain.append(w); if plain.count == 2, plain[0] == "launch" { plain += words; break }; continue }        // the rest is for the agent
    var value: String?; if let i = w.firstIndex(of: "=") { value = String(w[w.index(after: i)...]); w = String(w[..<i]) }
    if withValue.contains(w) { guard let v = value ?? (words.isEmpty ? nil : words.removeFirst()) else { fail("\(w) needs a value") }; given[w, default: []].append(v) }
    else if without.contains(w), value == nil { given[w] = [""] } else { fail("there is no \(w). See `dory --help`") }
}
func has(_ w: String) -> Bool { given[w] != nil }
func text(_ w: String) -> String? { given[w]?.last }
func whole(_ w: String, _ range: ClosedRange<Int>) -> Int? { text(w).map { guard let n = Int($0), range.contains(n) else { fail("\(w) takes a whole number from \(range.lowerBound)" + (range.upperBound == .max ? "" : " to \(range.upperBound)")) }; return n } }
func number(_ w: String, _ range: ClosedRange<Double>) -> Double? { text(w).map { guard let n = Double($0), range.contains(n) else { fail("\(w) takes a number from \(range.lowerBound) to \(range.upperBound)") }; return n } }

if has("--help") || plain == ["help"] { print(help); exit(0) }
if has("--version") { print("dory2-metal \(DoryServer.version)"); exit(0) }

let loops = whole("--loops", 1...4) ?? 4, context = whole("--context", 1...Assistant.largestContext) ?? 65_536
let thinkLimit: Int? = { let n = whole("--think-limit", 0...Int.max) ?? 32_768; return n == 0 ? nil : n }()
let weights: Weights = { switch text("--weights") { case nil: .bits8; case let w?: Weights(rawValue: w) ?? { if plain.first == "pull", w == "both" { return .bits8 }; fail("--weights takes 8bit or 4bit") }() } }()

func model() -> URL {
    let folder = text("--model").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Library.folder(weights)
    guard Library.isModel(folder) else { fail(text("--model") != nil ? "there is no model in \(folder.path)" : "the \(weights.rawValue) model is not here yet. Get it with `dory pull\(weights == .bits8 ? "" : " --weights \(weights.rawValue)")`") }; return folder
}
func load(_ room: Int = context) async throws -> Assistant { try await Assistant(folder: model(), loops: loops, context: room, small: has("--small")) }
func request(_ talk: [Message], goesOn: Bool = false) -> Assistant.Request {
    var r = Assistant.Request(talk); r.goesOn = goesOn; r.think = !has("--no-think"); r.briefly = has("--brief"); r.limit = whole("--max-tokens", 1...Int.max); r.mostReasoning = thinkLimit; r.guess = !has("--no-guess")
    if let limit = r.limit, limit < Assistant.Request.roomToThink, !r.briefly, text("--think-limit") == nil { r.think = false }          // reasoning would use up most of so little room
    r.sampling.temperature = number("--temperature", 0...10) ?? r.sampling.temperature; r.sampling.topP = number("--top-p", 0...1) ?? r.sampling.topP; r.sampling.seed = whole("--seed", 0...Int.max).map(UInt64.init) ?? UInt64.random(in: 0...0xFFFF_FFFF)
    if let s = text("--schema") {
        if s == "json" { r.format = .json } else { do { r.format = .schema(try JSON(parsing: String(contentsOfFile: s, encoding: .utf8))) } catch { fail("cannot read the schema \(s): \(error.localizedDescription)") } }
    }
    return r
}
/// Writes an answer to the terminal as it comes, and returns it. Its Markdown becomes bold text, lists and tables there, but a file or another program gets it as it is.
func show(_ dory: Assistant, _ r: Assistant.Request) async throws -> Message {
    var m = Message(.assistant, ""), thought = ""; let hide = has("--hide-thinking"), color = isatty(2) == 1, both = isatty(1) == 1
    var printer = Printer.isUseful && !has("--plain") && r.format == nil ? Printer() : nil
    for try await p in dory.respond(to: r) {
        switch p {
        case .reasoning(let s): thought += s; if !hide { say(color ? "\u{1B}[2m\(s)\u{1B}[0m" : s, end: "") }              // nothing to clean up if somebody stops the program here
        case .text(let s):
            if m.text.isEmpty, !thought.isEmpty, !hide { say(both || !color ? "\n" : "") }
            m.text += s; if printer != nil { printer!.add(s) } else { FileHandle.standardOutput.write(Data(s.utf8)) }
        case .calling, .arguments, .call: break
        case .done(let f, let a):
            if printer != nil { printer!.end() } else if !m.text.hasSuffix("\n") { FileHandle.standardOutput.write(Data("\n".utf8)) }
            if f == .limit { say("[stopped after \(a.tokens.count) tokens]") }
            if has("--stats") { say((color ? "\n" : "") + statistics(a, dory.weights, inColor: color)) }
        }
    }
    if !thought.isEmpty { m.reasoning = thought }; return m
}
/// Control-C stops what is running, and the program if nothing is.
final class Interrupt: @unchecked Sendable {
    private let lock = NSLock(); private var work: Task<Message, Error>?, source: DispatchSourceSignal
    init() { signal(SIGINT, SIG_IGN); source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global()); source.setEventHandler { [weak self] in guard let self else { return }; if let w = self.lock.withLock({ self.work }) { w.cancel() } else { print(); exit(130) } }; source.resume() }
    func run(_ f: @escaping @Sendable () async throws -> Message) async throws -> Message { let t = Task { try await f() }; lock.withLock { work = t }; defer { lock.withLock { work = nil } }; return try await t.value }
}
/// Memory that belongs to this program, the weights included as far as they were read.
func memory() -> Int {
    var x = task_vm_info_data_t(), n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let e = withUnsafeMutablePointer(to: &x) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }; return e == KERN_SUCCESS ? Int(x.phys_footprint) : 0
}

// MARK: - the commands

final class Shown: @unchecked Sendable {
    private let lock = NSLock(); private var last = "", at = Date.distantPast; private let live = isatty(2) == 1
    func step(_ s: Library.Step) {
        let (name, part): (String, String) = switch s {
        case .downloading(let f, let n, let all): ("downloading \(f)", "\(gb(n)) of \(gb(all))")
        case .checking(let f): ("checking \(f)", "")
        case .converting(let x): ("converting", "\(Int(100 * x)) %")
        }
        lock.withLock {
            if name != last { say((live && !last.isEmpty ? "\n" : "") + name, end: live ? "" : "\n"); last = name; at = .distantPast }
            if live, Date().timeIntervalSince(at) > 0.2 || part.hasPrefix("100") { say("\r\(name) \(part)\u{1B}[K", end: ""); at = Date() }
        }
    }
    func end() { if live { say("") } }
}

func pull() async throws {
    let wanted: [Weights] = text("--weights") == "both" ? [.bits8, .bits4] : [weights], missing = wanted.filter { !Library.installed($0) }
    if missing.isEmpty { return say("The model is here already, in \(wanted.map { Library.folder($0).path }.joined(separator: " and "))") }
    let shown = Shown(); try await Library.install(missing, keep: has("--keep")) { shown.step($0) }; shown.end()
    say("Ready, in \(missing.map { Library.folder($0).path }.joined(separator: " and ")). Try: dory \"Why is the sky blue?\"")
}
func settings() -> DoryServer.Settings {
    var s = DoryServer.Settings(); s.host = text("--host") ?? s.host; s.port = UInt16(whole("--port", 0...65_535) ?? Int(s.port)); s.key = text("--api-key") ?? ProcessInfo.processInfo.environment["DORY_API_KEY"]; if s.key == "" { s.key = nil }
    s.aliases = given["--alias"] ?? []; s.mostReasoning = thinkLimit; s.reasonsInShortAnswers = text("--think-limit") != nil; s.briefly = has("--brief"); s.temperature = number("--temperature", 0...10) ?? s.temperature; s.topP = number("--top-p", 0...1) ?? s.topP; s.origins = given["--allow-origin"] ?? []; return s
}
func serve() async throws {
    var s = settings(); if !has("--quiet") { s.log = { say($0) } }
    let dory = try await load(), server = try DoryServer(dory, s), port = try await server.start(), at = "http://\(s.host.contains(":") ? "[\(s.host)]" : s.host):\(port)"
    say("""
    Dory2.0-4B is ready at \(at), with \(loops) loop\(loops == 1 ? "" : "s")\(s.briefly ? " and short reasoning" : ""). Models: dory2-4b, and dory2-4b-k1 to dory2-4b-k4 for a fixed number of loops
      OpenAI     \(at)/v1
      Anthropic  \(at)
      Ollama     \(at)
    """)
    if s.key == nil, !["127.0.0.1", "::1", "localhost"].contains(s.host) { say("Careful: everybody who can reach \(s.host) can use this server. --api-key asks for a key") }
    while true { try await Task.sleep(nanoseconds: 1_000_000_000_000) }
}
/// Starts a coding agent that uses the model, with a server that ends with it, or with the one that is running already. The first word is its name, the others are for the agent.
func launch(_ words: [String]) async throws {
    let files = openFiles(), variables = ProcessInfo.processInfo.environment, path = variables["PATH"]
    guard let name = words.first else {
        return print("""
        Coding agents that `dory launch` can start with the model on this Mac:

        \(Agent.list(path: path))

        For example: dory launch pi "Write tests for parser.py"
        What stands after the name goes to the agent, and options for dory stand before it. --show prints the command and the settings, and starts nothing.
        """)
    }
    guard let agent = Agent(rawValue: name) else { fail("\(name) is not an agent that dory can start. `dory launch` lists them") }
    let about = ["--loops", "--weights", "--model", "--context", "--small", "--brief", "--think-limit", "--temperature", "--top-p"], wanted = about.filter(has)
    if let w = given.keys.filter({ !(about + ["--port", "--api-key", "--quiet", "--show"]).contains($0) }).min() { fail("\(w) has no effect on `dory launch`. Options for \(agent.name) stand after `\(agent.rawValue)`") }
    var s = settings(); let theirs = Array(words.dropFirst()), place = "http://127.0.0.1:\(s.port)", room = has("--context") ? context : ProcessInfo.processInfo.physicalMemory >= 32 << 30 ? 131_072 : 65_536
    var running: RunningServer?; if has("--port") { running = try await .find(place, key: s.key) } else if wanted.isEmpty { running = try? await .find(place, key: s.key) }
    if running != nil, let w = wanted.first { fail("\(w) cannot change the server that is running at \(place)") }
    if has("--show") {
        let options = wanted.flatMap { w in [w] + given[w]!.suffix(1).filter { !$0.isEmpty } } + (has("--context") || room == 65_536 ? [] : ["--context", String(room)]) + ["--port", "--api-key"].flatMap { w in has(w) ? [w, text(w)!] : [] }
        print(running == nil ? "# This needs a server: \((["dory", "serve"] + options).map(Launch.quoted).joined(separator: " "))" : "# This uses the server that is running at \(place)")
        let l = agent.launch(theirs, with: running ?? RunningServer(place, key: s.key, context: room), briefly: s.briefly, files: FileManager.default.temporaryDirectory) { o in agent.program(path: path).map { mentions($0, o) } ?? false }
        return print(l.script(from: variables))
    }
    guard let program = agent.program(path: path) else { fail("\(agent.name) is not installed. \(agent.page) says how to do that") }
    if running == nil, has("--port") { fail("there is no dory server at \(place). `dory serve --port \(s.port)` starts one") }
    var own: DoryServer?
    if running == nil { s.port = 0; own = try DoryServer(try await load(room), s); running = RunningServer("http://127.0.0.1:\(try await own!.start())", key: s.key, context: room) }
    if !has("--quiet") { say(own == nil ? "\(agent.name) uses the server at \(place)" : "\(agent.name) uses Dory2.0-4B with \(loops) loop\(loops == 1 ? "" : "s")\(s.briefly ? " and short reasoning" : "")") }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dory-\(getpid())", isDirectory: true), l = agent.launch(theirs, with: running!, briefly: s.briefly, files: folder) { mentions(program, $0) }
    let status: Int32; do {
        defer { try? FileManager.default.removeItem(at: folder) }
        if !l.files.isEmpty { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }; for f in l.files { try Data(f.text.utf8).write(to: f.url) }
        status = try await run(program, l.arguments, environment: l.environment(from: variables), files: files)
    }
    withExtendedLifetime(own) { _exit(status) }       // at once, although the model may be writing an answer that nobody waits for any more
}
func chat() async throws {
    let folder = model(), system = text("--system"); guard Chat.isPossible, !has("--plain") else { return try await plainChat() }
    var s = ChatSettings(); s.version = DoryServer.version; s.folder = (folder.path as NSString).abbreviatingWithTildeInPath; s.system = system; s.loops = loops; s.stats = has("--stats"); s.showsReasoning = !has("--hide-thinking"); s.isData = has("--schema")
    s.wanted = text("--weights") == nil ? nil : weights; s.history = Library.home.appendingPathComponent("history"); s.request = { request($0) }
    let shown = [("--temperature", "temperature "), ("--top-p", "top-p "), ("--seed", "seed "), ("--max-tokens", "tokens at most: "), ("--think-limit", "reasoning at most: "), ("--context", "room for tokens: "), ("--schema", "JSON after ")]
    s.options = shown.compactMap { name, words in text(name).map { words + $0 } } + (system == nil ? [] : ["instructions from --system"]) + (has("--small") ? ["with less memory"] : [])
    s.unused = given.keys.filter { ["--keep", "--quiet", "--host", "--port", "--api-key", "--alias", "--allow-origin"].contains($0) }.sorted()
    try await Chat.run(s) { try await load() }
}
/// The conversation as mere text, for other programs and for terminals that cannot do more.
func plainChat() async throws {
    let dory = try await load(), stop = Interrupt(); var talk = text("--system").map { [Message(.system, $0)] } ?? []; let start = talk, r = request([Message(.user, "")])
    say("Dory2.0-4B with \(dory.weights.name), \(loops) loop\(loops == 1 ? "" : "s") and \(!r.reasons ? "no" : r.briefly ? "short" : "normal") reasoning. /new starts over, /exit or Control-D ends, Control-C stops an answer.")
    while true {
        say("\n> ", end: ""); guard let line = readLine() else { say(""); return }; let q = line.trimmingCharacters(in: .whitespaces)
        switch q { case "": continue; case "/exit", "/quit", "/bye": return; case "/new", "/clear": talk = start; say("(a new conversation)"); continue; default: break }
        let r = request(talk + [Message(.user, q)], goesOn: true)
        do { let m = try await stop.run { try await show(dory, r) }; if Task.isCancelled { return }; if m.text.isEmpty { say("(stopped)") } else { talk += [Message(.user, q), m] } }
        catch is CancellationError { say("(stopped)") } catch let e as DoryError { say("dory: \(e.localizedDescription)") }
    }
}
func ask(_ parts: [String]) async throws {
    let question = parts.map { $0 == "-" ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) : $0 }.joined(separator: parts.contains("-") ? "\n\n" : " ").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !question.isEmpty else { fail("there is no question") }; let r = request((text("--system").map { [Message(.system, $0)] } ?? []) + [Message(.user, question)])
    _ = try await show(try await load(), r)
}
func bench() async throws {
    let dory = try await load(); print(String(format: "%@, loaded in %.2f s\n\nTokens per second:", dory.weights.name, dory.loadSeconds)); fflush(stdout)
    let code = (1...12).map { "def step_\($0)(value):\n    result = value * \($0)\n    return result\n" }.joined(separator: "\n")
    let tasks = [("Writing prose", "Write a story of about 300 words about a lighthouse keeper."), ("Writing code", "Write a Python class for a binary search tree with insert, find and delete, and tests for it."), ("Changing a text", "Rename `result` to `output` everywhere in this code and print all of it:\n\n" + code)]
    let long = String(repeating: "The quick brown fox jumps over the lazy dog while the river runs past the old mill. ", count: 120)
    var report = Report(["Loops"] + tasks.map(\.0) + ["Reading"])
    for k in text("--loops") == nil ? Array(1...4) : [loops] {
        report.add("\(k)")
        for (_, q) in tasks { var r = request([Message(.user, q)]); r.loops = k; r.think = false; r.limit = 400; r.sampling.temperature = 0; for try await p in dory.respond(to: r) { if case .done(_, let a) = p { report.add(String(format: "%.0f", a.tokensPerSecond)) } } }
        var r = Assistant.Request([Message(.user, "\(k) \(long)")]); r.loops = k; r.limit = 1; for try await p in dory.respond(to: r) { if case .done(_, let a) = p { report.add(String(format: "%.0f", Double(a.promptTokens - a.reused) / a.promptSeconds)) } }
    }
    report.end(); print("\nMemory: \(gb(memory()))")
}
func info() {
    print("dory2-metal \(DoryServer.version)\nmodels in \(Library.home.path)")
    for w in Weights.allCases { let f = Library.folder(w), n = (try? FileManager.default.attributesOfItem(atPath: f.appendingPathComponent("dory2.safetensors").path)[.size] as? Int) ?? nil; print("  \(w.rawValue)  " + (Library.installed(w) ? "installed, \(gb(n ?? 0))" : "not installed")) }
    print("made from \(Library.repository)\n  revision \(Library.revision)")
}

do {
    switch plain.first {
    case nil: if isatty(0) == 1, isatty(1) == 1, given.isEmpty { print(help) } else if isatty(0) == 1 { fail("there is no question. See `dory --help`") } else { try await ask(["-"]) }
    case "pull" where plain.count == 1: try await pull()
    case "serve" where plain.count == 1: try await serve()
    case "launch": try await launch(Array(plain.dropFirst()))
    case "chat" where plain.count == 1: try await chat()
    case "bench" where plain.count == 1: try await bench()
    case "info" where plain.count == 1: info()
    case "convert" where plain.count == 2:
        let shown = Shown(); try Library.convert(URL(fileURLWithPath: plain[1], isDirectory: true), weights, to: text("--model").map { URL(fileURLWithPath: $0, isDirectory: true) }) { shown.step($0) }; shown.end()
        say("Ready, in \((text("--model").map { URL(fileURLWithPath: $0) } ?? Library.folder(weights)).path)")
    case "ask" where plain.count > 1: try await ask(Array(plain.dropFirst()))
    default: try await ask(plain)
    }
} catch is CancellationError { exit(130) } catch { fail(error.localizedDescription) }
