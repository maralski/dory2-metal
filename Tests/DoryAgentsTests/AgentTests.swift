// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import DoryServer
import Foundation
import JavaScriptCore
import Testing
@testable import DoryAgents

/// Where the files for an agent would be.
let folder = URL(fileURLWithPath: "/tmp/x", isDirectory: true)
let server = RunningServer("http://127.0.0.1:8427", key: "secret", context: 131_072), open = RunningServer("http://127.0.0.1:8427", context: 65_536)
extension Agent { func launch(_ words: String..., with s: RunningServer = server, briefly: Bool = false) -> Launch { launch(words, with: s, briefly: briefly, files: folder) { _ in false } } }
extension Launch {
    subscript(_ name: String) -> String? { variables.first { $0.name == name }?.value }
    func json(_ i: Int = 0) throws -> JSON { try JSON(parsing: files[i].text) }
    /// Everything that the agent gets to see.
    var all: String { ([program] + arguments + variables.map { "\($0.name)=\($0.value ?? "")" } + files.map(\.text)).joined(separator: "\n") }
}

struct AgentTests {
    /// Whatever its way: each agent gets the address, the key and the model, files are where it is told, and what somebody typed comes last.
    @Test(arguments: Agent.allCases) func getsWhatItNeeds(_ a: Agent) throws {
        let l = a.launch("fix", "it's broken"); #expect(l.program == a.rawValue && l.arguments.suffix(2) == ["fix", "it's broken"])
        #expect(l.all.contains("http://127.0.0.1:8427") && l.all.contains("secret") && l.all.contains("dory2-4b"))
        for f in l.files { #expect(f.url.deletingLastPathComponent().path == folder.path && (l.arguments + l.variables.map { $0.value ?? "" }).contains(f.url.path)) }
        if a != .claw { #expect(l.all.contains("131072")) }                                                                                  // Claw cannot be told how much fits
        #expect(!l.arguments.contains { $0.contains("secret") }, "everybody on this Mac can read the arguments of a program")
        let without = a.launch(with: open); #expect(!without.all.contains("secret")); if a != .claw { #expect(without.all.contains("65536")) }
    }
    @Test func answersLeaveRoomForTheConversation() { #expect([262_144, 131_072, 65_536, 4096].map { RunningServer("", context: $0).answer } == [32_000, 32_000, 16_384, 1024]) }

    @Test func opencode() throws {
        let l = Agent.opencode.launch(), x = try JSON(parsing: try #require(l["OPENCODE_CONFIG_CONTENT"])), p = try #require(x["provider"]?["dory2-metal"])
        #expect(l.arguments == [] && l.files.isEmpty); #expect(x["model"] == "dory2-metal/dory2-4b" && x["small_model"] == "dory2-metal/dory2-4b-k1")
        #expect(x["agent"]?["build"]?["model"] == x["model"] && x["agent"]?["plan"]?["model"] == x["model"])
        #expect(p["npm"] == "@ai-sdk/openai-compatible" && p["options"] == ["baseURL": "http://127.0.0.1:8427/v1", "apiKey": "secret"])
        #expect(p["models"]?["dory2-4b"]?["limit"] == ["context": 131_072, "output": 32_000] && p["models"]?["dory2-4b-k1"]?["limit"] == ["context": 131_072, "output": 1024])
        #expect(try JSON(parsing: Agent.opencode.launch(with: open)["OPENCODE_CONFIG_CONTENT"]!)["provider"]?["dory2-metal"]?["options"] == ["baseURL": "http://127.0.0.1:8427/v1"])
        // Version 2 needs a server of its own for these settings. Its commands take the option after their name.
        func words(_ w: String...) -> [String] { Agent.opencode.launch(w, with: server, files: folder) { $0 == "--standalone" }.arguments }
        #expect(words() == ["--standalone"] && words("--continue") == ["--standalone", "--continue"] && words("some/folder") == ["--standalone", "some/folder"] && words("run", "--auto", "hi") == ["run", "--standalone", "--auto", "hi"])
    }
    @Test func pi() throws {
        let l = Agent.pi.launch("-p", "hi"), text = l.files[0].text; #expect(l.arguments == ["-e", "/tmp/x/dory-pi.ts", "--provider", "dory2-metal", "--model", "dory2-4b", "-p", "hi"] && l.variables.isEmpty)
        let start = "export default function (pi) {\n  pi.registerProvider(\"dory2-metal\", ", end = try #require(text.range(of: ");\n")); #expect(text.hasPrefix(start) && text.hasSuffix("\n}"))
        let x = try JSON(parsing: String(text[..<end.lowerBound].dropFirst(start.count))); #expect(x["baseUrl"] == "http://127.0.0.1:8427/v1" && x["api"] == "openai-completions" && x["apiKey"] == "secret")
        let m = try #require(x["models"]?.array?.first); #expect(m["id"] == "dory2-4b" && m["reasoning"] == true && m["thinkingLevelMap"] == ["off": "none"] && m["contextWindow"] == 131_072 && m["maxTokens"] == 32_000)
    }
    /// Older versions of pi run a call although the limit has cut it off. The file for pi keeps them from it, and changes nothing about other models that somebody uses in pi.
    @Test func piRunsNoCallThatWasCutOff() throws {
        let js = try #require(JSContext()), file = Agent.pi.launch().files[0].text; js.exceptionHandler = { _, e in Issue.record("\(e!)") }
        js.evaluateScript("let on = {}; (\(file.replacingOccurrences(of: "export default ", with: "")))({ registerProvider() {}, on(what, f) { on[what] = f } })")
        func ends(_ role: String, _ provider: String?, _ reason: String?) -> Bool {              // whether pi may not run a call after this message
            js.evaluateScript("on.message_end({ message: \((["role": .string(role), "provider": provider.map { .string($0) } ?? nil, "stopReason": reason.map { .string($0) } ?? nil] as JSON).compact) }); (on.tool_call({}) ?? {}).block === true").toBool()
        }
        #expect(!js.evaluateScript("on.tool_call({})?.block === true").toBool()); #expect(!ends("assistant", "dory2-metal", "toolUse")); #expect(ends("assistant", "dory2-metal", "length"))
        #expect(ends("toolResult", nil, nil))                                                     // the result of the first call, and then comes the second one of the same answer
        #expect(!ends("assistant", "other", "length")); #expect(js.evaluateScript("on.message_end({ message: { role: 'assistant', provider: 'dory2-metal', stopReason: 'length' } }); on.tool_call({}).reason").toString().contains("limit"))
    }
    /// The file with settings says the same as the variables. It wins over variables in the settings of the user, where a provider may stand.
    @Test func claude() throws {
        let l = Agent.claude.launch("-p", "hi"), x = try #require(try l.json()["env"]?.object); #expect(l.arguments == ["--settings", "/tmp/x/dory-claude.json", "-p", "hi"])
        #expect(x.count == l.variables.count); for v in l.variables { #expect(x.first { $0.key == v.name }?.value.string == v.value ?? "") }
        #expect(l["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:8427" && l["ANTHROPIC_AUTH_TOKEN"] == "secret" && l["CLAUDE_CODE_MAX_CONTEXT_TOKENS"] == "131072" && l["ANTHROPIC_DEFAULT_HAIKU_MODEL"] == "dory2-4b-k1")
        for v in ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_FABLE_MODEL", "CLAUDE_CODE_SUBAGENT_MODEL"] { #expect(l[v] == "dory2-4b") }
        let e = l.environment(from: ["ANTHROPIC_API_KEY": "sk-1", "CLAUDE_CODE_USE_BEDROCK": "1", "HOME": "/me", "ANTHROPIC_MODEL": "opus"]); #expect(e["ANTHROPIC_API_KEY"] == nil && e["CLAUDE_CODE_USE_BEDROCK"] == nil && e["HOME"] == "/me" && e["ANTHROPIC_MODEL"] == "dory2-4b")
    }
    @Test func theOthers() throws {
        let p = "model_providers.dory2-metal."
        #expect(Agent.codex.launch("exec", "hi", with: open).arguments == ["model=dory2-4b", "model_provider=dory2-metal", "model_context_window=65536", p + "name=dory2-metal", p + "base_url=http://127.0.0.1:8427/v1", p + "wire_api=responses"].flatMap { ["-c", $0] } + ["exec", "hi"])
        #expect(Agent.codex.launch().arguments.last == p + "env_key=DORY_API_KEY" && Agent.codex.launch()["DORY_API_KEY"] == "secret")
        #expect(Agent.goose.launch().arguments == ["session"] && Agent.goose.launch("run", "-t", "hi").arguments == ["run", "-t", "hi"] && Agent.goose.launch(with: open)["OPENAI_API_KEY"] == "none")
        let q = Agent.qwen.launch(); #expect(q["QWEN_CODE_SYSTEM_DEFAULTS_PATH"] == "/tmp/x/dory-qwen.json"); #expect(try q.json() == ["model": ["generationConfig": ["contextWindowSize": 131_072]]])
        let a = try Agent.aider.launch().json(); #expect(a["openai/dory2-4b"]?["max_input_tokens"] == 131_072 && a["openai/dory2-4b-k1"]?["max_output_tokens"] == 32_000)
        #expect(Agent.claw.launch("prompt", "hi").arguments == ["--model", "local/dory2-4b", "prompt", "hi"] && Agent.claw.launch().environment(from: ["OLLAMA_HOST": "0.0.0.0"])["OLLAMA_HOST"] == nil)
    }

    /// These say by themselves how much to reason, so the server would not keep it short. The others leave it to the server.
    @Test func reasonsBriefly() throws {
        let less: [Agent: [String]] = [.pi: ["--thinking", "low"], .claude: ["--effort", "low"], .codex: ["-c", "model_reasoning_effort=low"]]
        for a in Agent.allCases {
            var expected = a.launch("x", with: open).arguments; #expect(expected.popLast() == "x"); expected += less[a] ?? []; expected.append("x")
            #expect(a.launch("x", with: open, briefly: true).arguments == expected)
        }
        #expect(try Agent.claude.launch(briefly: true).json()["env"]?["CLAUDE_CODE_EFFORT_LEVEL"] == "" && Agent.claude.launch().json()["env"]?["CLAUDE_CODE_EFFORT_LEVEL"] == nil)
    }

    @Test func showsWhatToType() throws {
        var l = Launch(program: "pi", arguments: ["-p", "it's $HOME", "", "a=b/c"]); l.variables = [("A", "1 2"), ("GONE", nil), ("B", "x")]; l.files = [(folder.appendingPathComponent("a b"), "{}")]
        #expect(l.script(from: [:]) == "cat > '/tmp/x/a b' <<'END'\n{}\nEND\nA='1 2' \\\nB=x \\\npi -p 'it'\\''s $HOME' '' a=b/c"); #expect(l.script(from: ["GONE": "1"]).contains("END\nenv -u GONE \\\nA='1 2' \\\nB=x \\\npi -p "))
    }
}

/// With programs that are shell scripts.
struct RunTests {
    let here = FileManager.default.temporaryDirectory.appendingPathComponent("dory-agents-\(UUID().uuidString)", isDirectory: true)
    init() throws { try FileManager.default.createDirectory(at: here, withIntermediateDirectories: true) }
    func script(_ text: String, _ name: String = "agent", mode: Int = 0o755) throws -> URL {
        let u = here.appendingPathComponent(name); try Data("#!/bin/sh\n\(text)\n".utf8).write(to: u); try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: u.path); return u
    }
    func written(_ name: String = "out") throws -> String { try String(contentsOf: here.appendingPathComponent(name), encoding: .utf8) }

    @Test func getsItsWordsAndVariables() async throws {
        let p = try script("printf '%s|' \"$0\" \"$@\" \"$A\" \"$HOME\" > \"$OUT\"; exit 7"), out = here.appendingPathComponent("out").path
        #expect(try await run(p, ["one two", "", "ä'\"$x"], environment: ["A": "b c", "OUT": out]) == 7); #expect(try written() == "\(p.path)|one two||ä'\"$x|b c||")
    }
    @Test func endsAsAShellWouldSay() async throws {
        #expect(try await run(try script("exit 0"), [], environment: [:]) == 0); #expect(try await run(try script("kill -TERM $$"), [], environment: [:]) == 143)
        await #expect(throws: DoryError.self) { try await run(here.appendingPathComponent("nothing"), [], environment: [:]) }
    }
    /// The agent must react to Control-C as usual, although this program does not. And it gets no files but the three that every program has, and those that it should get.
    @Test func startsAfresh() async throws {
        let file = Darwin.open("/dev/null", O_RDONLY); defer { close(file) }; #expect(file > 2)
        #expect(try await run(try script("kill -INT $$; sleep 1"), [], environment: [:]) == 130)
        let there = try script("[ -e /dev/fd/\(file) ]"); #expect(try await run(there, [], environment: [:]) == 1); #expect(try await run(there, [], environment: [:], files: [0, 1, 2, file]) == 0)
        #expect(openFiles().contains(file)); _ = fcntl(file, F_SETFD, FD_CLOEXEC); #expect(!openFiles().contains(file))
    }
    @Test func isFoundAsAShellFindsIt() throws {
        for d in ["a/pi", "b", "c"] { try FileManager.default.createDirectory(at: here.appendingPathComponent(d), withIntermediateDirectories: true) }
        _ = try script("", "b/pi", mode: 0o644); let right = try script("", "c/pi"), path = ["a", "b", "c"].map { here.appendingPathComponent($0).path }.joined(separator: ":")
        #expect(Agent.pi.program(path: "/nowhere::" + path)?.path == right.path && Agent.goose.program(path: path) == nil && Agent.pi.program(path: nil) == nil)
        let lines = Agent.list(path: path).split(separator: "\n"); #expect(lines.count == Agent.allCases.count && lines.contains { $0.hasPrefix("    pi ") && $0.hasSuffix(right.path) } && lines.contains { $0.contains("goose") && $0.contains("https://goose-docs.ai") })
    }
    @Test func isAskedForAnOption() throws { #expect(mentions(try script("[ \"$1\" = --help ] && echo '  --standalone  Run alone' >&2"), "--standalone")); #expect(!mentions(try script("echo '--stand'"), "--standalone") && !mentions(here.appendingPathComponent("nothing"), "-")) }
}

/// The server and what looks for it have to fit together.
struct FindTests {
    struct Silent: Backend {
        let context = 1234; func text(of tokens: [Int]) -> String { "" }; func tokens(of r: Assistant.Request) -> [Int] { [] }
        func respond(to r: Assistant.Request) -> AsyncThrowingStream<Assistant.Output, Error> { AsyncThrowingStream { $0.finish() } }
    }
    @Test func findsTheServer() async throws {
        var s = DoryServer.Settings(); s.port = 0; let one = try DoryServer(Silent(), s), at = "http://127.0.0.1:\(try await one.start())"; defer { one.stop() }
        #expect(try await RunningServer.find(at, key: nil) == RunningServer(at, context: 1234))
        s.key = "secret"; let two = try DoryServer(Silent(), s), closed = "http://127.0.0.1:\(try await two.start())"; defer { two.stop() }
        #expect(try await RunningServer.find(closed, key: "secret") == RunningServer(closed, key: "secret", context: 1234)); await #expect(throws: DoryError.self) { try await RunningServer.find(closed, key: nil) }
        #expect(try await RunningServer.find("http://127.0.0.1:1", key: nil) == nil)
    }
}
