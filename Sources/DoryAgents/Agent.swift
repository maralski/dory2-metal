// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import DoryKit
import Foundation

/// A server with the model, as a program has to know it.
public struct RunningServer: Sendable, Equatable {
    /// For example `http://127.0.0.1:8427`
    public var address: String
    public var key: String?
    /// Most tokens for a conversation and its next answer together
    public var context: Int
    public init(_ address: String, key: String? = nil, context: Int) { self.address = address; self.key = key; self.context = context }

    /// Most tokens for an answer, with the reasoning, which can take 32,768. opencode and pi never ask for more than 32,000. Where there is little room, a quarter of it, so that enough is left for the conversation.
    var answer: Int { min(32_000, context / 4) }

    /// The server at this address, if one is running there and has the model.
    public static func find(_ address: String, key: String?) async throws -> RunningServer? {
        guard let url = URL(string: address + "/v1/models") else { return nil }
        var r = URLRequest(url: url, timeoutInterval: 3); if let key { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let c = URLSessionConfiguration.ephemeral; c.connectionProxyDictionary = [:]; let session = URLSession(configuration: c); defer { session.invalidateAndCancel() }
        guard let (data, answer) = try? await session.data(for: r), let x = try? JSON(data) else { return nil }
        if (answer as? HTTPURLResponse)?.statusCode == 401, x["error"]?["code"] == "invalid_api_key" { throw DoryError.network("the server at \(address) asks for a key. --api-key or the variable DORY_API_KEY tells it") }
        guard let model = x["data"]?.array?.first(where: { $0["id"] == "dory2-4b" }) else { return nil }
        return RunningServer(address, key: key, context: model["context_length"]?.int ?? 65_536)
    }
}

/// How to start an agent this one time: what to write after its name, variables, and files for it to read.
public struct Launch: Sendable {
    public var program: String, arguments: [String]
    /// One without a value is taken away.
    public var variables: [(name: String, value: String?)] = []
    public var files: [(url: URL, text: String)] = []

    /// The environment for it, made from the one that is there.
    public func environment(from given: [String: String]) -> [String: String] { var e = given; for v in variables { e[v.name] = v.value }; return e }

    /// The same as lines for a shell, to read or to copy.
    public func script(from given: [String: String]) -> String {
        let away = variables.filter { $0.value == nil && given[$0.name] != nil }.map { "-u \($0.name)" }, set = variables.compactMap { v in v.value.map { "\(v.name)=\(Launch.quoted($0))" } }
        let files = files.map { "cat > \(Launch.quoted($0.url.path)) <<'END'\n\($0.text)\nEND\n" }, command = ([program] + arguments).map(Launch.quoted).joined(separator: " ")
        return files.joined() + ((away.isEmpty ? [] : [(["env"] + away).joined(separator: " ")]) + set + [command]).joined(separator: " \\\n")
    }
    public static func quoted(_ s: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
        return !s.isEmpty && s.unicodeScalars.allSatisfy(plain.contains) ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// The coding agents that can be started with the model. Each has a way of its own to be told where the server is, and how long a conversation and an answer may be.
/// All of it is for one run: the settings that somebody has made for an agent stay as they are, and what they say about other things still counts.
public enum Agent: String, CaseIterable, Sendable {
    case opencode, pi, claude, codex, goose, qwen, aider, claw, miniSWE = "mini-swe-agent"

    public var name: String { switch self { case .claude: "Claude Code"; case .codex: "Codex"; case .qwen: "Qwen Code"; case .claw: "Claw"; default: rawValue } }
    /// Where it says how to install it.
    public var page: String {
        switch self {
        case .opencode: "https://opencode.ai"
        case .pi: "https://pi.dev"
        case .claude: "https://claude.com/product/claude-code"
        case .codex: "https://developers.openai.com/codex"
        case .goose: "https://goose-docs.ai"
        case .qwen: "https://github.com/QwenLM/qwen-code"
        case .aider: "https://aider.chat"
        case .claw: "https://github.com/ultraworkers/claw-code"
        case .miniSWE: "https://mini-swe-agent.com"
        }
    }

    /// - Parameters:
    ///   - words: what the agent gets besides, as somebody typed it. It comes last, so that it wins.
    ///   - briefly: whether the model should reason less. The server sees to that where a request does not say how much. Those of pi and Claude Code always do, and those of Codex if its settings do.
    ///   - folder: where the files for the agent will be.
    ///   - knows: whether the installed program has this option. Only asked where it matters.
    public func launch(_ words: [String], with server: RunningServer, briefly: Bool = false, files folder: URL, knows: (String) -> Bool) -> Launch {
        let model = "dory2-4b", quick = "dory2-4b-k1", openAI = server.address + "/v1", key = server.key ?? "none", context = JSON(server.context), answer = JSON(server.answer)
        var l = Launch(program: rawValue, arguments: words)
        func file(_ name: String, _ text: String) -> String { let u = folder.appendingPathComponent(name); l.files.append((u, text)); return u.path }
        switch self {
        case .opencode:
            func limits(_ name: String, _ answer: JSON) -> JSON { ["name": .string(name), "limit": ["context": context, "output": answer]] }
            // Titles come from one loop and with too few tokens for reasoning. Otherwise the first answer would have to wait for them. `build` and `plan` are named because they can have a model of their own.
            let mine: JSON = ["model": .string("dory2-metal/" + model)], provider: JSON = [
                "npm": "@ai-sdk/openai-compatible", "name": "dory2-metal", "options": .object(leavingOutNil: ["baseURL": .string(openAI), "apiKey": server.key.map { .string($0) }]),
                "models": .object([.init(model, limits("Dory2.0-4B", answer)), .init(quick, limits("Dory2.0-4B, 1 loop", 1024))])]
            let settings: JSON = ["model": .string("dory2-metal/" + model), "small_model": .string("dory2-metal/" + quick), "agent": ["build": mine, "plan": mine], "provider": ["dory2-metal": provider]]
            l.variables = [("OPENCODE_CONFIG_CONTENT", settings.compact)]
            // All windows of version 2 share a server in the background. If it runs already, it does not see these settings, and if not, it would keep them. With this option the window has a server of its own.
            if knows("--standalone") { l.arguments.insert("--standalone", at: ["run", "mini", "acp"].contains(words.first) ? 1 : 0) }
        case .pi:
            // Without the map, pi says nothing about reasoning when it is switched off there, and the model would reason as usual.
            let provider: JSON = ["name": "dory2-metal", "baseUrl": .string(openAI), "api": "openai-completions", "apiKey": .string(key), "models": [
                ["type": "chat", "id": .string(model), "name": "Dory2.0-4B", "reasoning": true, "thinkingLevelMap": ["off": "none"], "input": ["text"], "cost": ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0], "contextWindow": context, "maxTokens": answer]]]
            // The server says when the limit has cut off a call, but pi runs it all the same up to version 0.80.3, and half a file is written. Newer versions refuse all calls of such an answer by themselves.
            let addOn = file("dory-pi.ts", """
                export default function (pi) {
                  pi.registerProvider("dory2-metal", \(provider.compact));
                  let cut = false;
                  pi.on("message_end", ({ message: m }) => { if (m.role === "assistant") cut = m.provider === "dory2-metal" && m.stopReason === "length"; });
                  pi.on("tool_call", () => cut ? { block: true, reason: "Nothing was done, because the answer reached its limit of tokens in the middle of a call. Make the call again, and write a long file in several shorter parts." } : undefined);
                }
                """)
            l.arguments = ["-e", addOn, "--provider", "dory2-metal", "--model", model] + (briefly ? ["--thinking", "low"] : []) + words
        case .claude:
            // The names of Anthropic's models stand for this one, too: a subagent or a command can ask for them. Without DISABLE_1M, Claude Code would then change `"model": "opus"` in the user's settings into "opus[1m]", for good.
            let set = [("ANTHROPIC_BASE_URL", server.address), ("ANTHROPIC_AUTH_TOKEN", key), ("ANTHROPIC_MODEL", model), ("ANTHROPIC_DEFAULT_OPUS_MODEL", model), ("ANTHROPIC_DEFAULT_SONNET_MODEL", model), ("ANTHROPIC_DEFAULT_FABLE_MODEL", model),
                       ("ANTHROPIC_DEFAULT_HAIKU_MODEL", quick), ("CLAUDE_CODE_SUBAGENT_MODEL", model), ("CLAUDE_CODE_SUBAGENT_MODEL_FORCE", "1"), ("CLAUDE_CODE_MAX_CONTEXT_TOKENS", String(server.context)),
                       ("CLAUDE_CODE_DISABLE_1M_CONTEXT", "1")]
            let away = ["ANTHROPIC_API_KEY"] + ["BEDROCK", "VERTEX", "FOUNDRY", "MANTLE", "ANTHROPIC_AWS", "ANTHROPIC_GOOGLE_CLOUD"].map { "CLAUDE_CODE_USE_" + $0 } + (briefly ? ["CLAUDE_CODE_EFFORT_LEVEL"] : [])          // would win over --effort
            l.variables = set.map { ($0.0, $0.1) } + away.map { ($0, nil) }
            // Variables in the settings file of Claude Code win over those of the shell. These here win over both.
            l.arguments = ["--settings", file("dory-claude.json", JSON.object([.init("env", .object(set.map { .init($0.0, .string($0.1)) } + away.map { .init($0, "") }))]).spaced)] + (briefly ? ["--effort", "low"] : []) + words
        case .codex:
            let p = "model_providers.dory2-metal."
            var s = ["model=\(model)", "model_provider=dory2-metal", "model_context_window=\(server.context)", p + "name=dory2-metal", p + "base_url=\(openAI)", p + "wire_api=responses"]
            if briefly { s.append("model_reasoning_effort=low") }
            if server.key != nil { s.append(p + "env_key=DORY_API_KEY"); l.variables = [("DORY_API_KEY", key)] }
            l.arguments = s.flatMap { ["-c", $0] } + words
        case .goose:
            // It would ask the model for a name for the session, and the answer would have to wait for that.
            l.variables = [("GOOSE_PROVIDER", "openai"), ("GOOSE_MODEL", model), ("OPENAI_HOST", server.address), ("OPENAI_BASE_PATH", "v1/chat/completions"), ("OPENAI_API_KEY", key), ("GOOSE_CONTEXT_LIMIT", String(server.context)),
                           ("GOOSE_DISABLE_SESSION_NAMING", "true")]
            if words.isEmpty { l.arguments = ["session"] }
        case .qwen:
            // There is no variable for the context. It assumes 200,000 tokens for a model that it does not know.
            let defaults = file("dory-qwen.json", (["model": ["generationConfig": ["contextWindowSize": context]]] as JSON).spaced)
            l.variables = [("OPENAI_BASE_URL", openAI), ("OPENAI_API_KEY", key), ("OPENAI_MODEL", model), ("QWEN_CODE_SYSTEM_DEFAULTS_PATH", defaults)]
            l.arguments = ["--auth-type", "openai", "--model", model] + words
        case .aider:
            let about: JSON = ["max_tokens": answer, "max_input_tokens": context, "max_output_tokens": answer, "input_cost_per_token": 0, "output_cost_per_token": 0, "litellm_provider": "openai", "mode": "chat"]
            let limits = file("dory-aider.json", JSON.object([.init("openai/" + model, about), .init("openai/" + quick, about)]).spaced)
            l.variables = [("OPENAI_API_BASE", openAI), ("OPENAI_BASE_URL", openAI), ("OPENAI_API_KEY", key)]
            l.arguments = ["--model", "openai/" + model, "--weak-model", "openai/" + quick, "--model-metadata-file", limits] + words
        case .claw:
            // Without `local/` it would ask Anthropic for a model of this name as soon as somebody has a key for Anthropic. OLLAMA_HOST would win over the address.
            l.variables = [("OPENAI_BASE_URL", openAI), ("OPENAI_API_KEY", key), ("OLLAMA_HOST", nil)]; l.arguments = ["--model", "local/" + model] + words
        case .miniSWE:
            l.variables = [("OPENAI_API_KEY", key), ("MSWEA_COST_TRACKING", "ignore_errors"), ("MSWEA_CONFIGURED", "true")]
            l.arguments = ["--model", "openai/" + model, "-c", "mini.yaml", "-c", "model.context_window=\(server.context)", "-c", "model.model_kwargs.api_base=\(openAI)"] + words
        }
        return l
    }

    /// Where its program is, looked up in the folders of PATH.
    public func program(path: String?) -> URL? {
        (path ?? "").split(separator: ":").lazy.map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent(rawValue) }
            .first { var folder: ObjCBool = false; return FileManager.default.fileExists(atPath: $0.path, isDirectory: &folder) && !folder.boolValue && FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// All of them, one per line, and whether they are here.
    public static func list(path: String?) -> String {
        let wide = allCases.map(\.rawValue.count).max()! + 3
        return allCases.map { "    " + $0.rawValue.padding(toLength: wide, withPad: " ", startingAt: 0) + ($0.program(path: path).map(\.path) ?? "not installed, see \($0.page)") }.joined(separator: "\n")
    }
}
