# Settings for programs

Start the server with `dory serve`. Every setting below was tested with the version of the program named next to it, in a Linux container: each agent had to create a file with its own tools, without questions in between.
Where a program insists on a key, `none` will do.

Some advice for agents:

- Their system messages are long, and the first answer has to wait until the model has read it: 27,000 tokens in Claude Code take over a minute with 4 loops. After that it is remembered, and the next request starts at once.
- `dory2-4b-k1` reads and writes about twice as fast as `dory2-4b`, which runs 4 loops. It suits titles, summaries and other side jobs. For the agent itself stay with `dory2-4b`: it solved almost three times as many [programming tasks](../README.md#tested-with-agents).
- opencode and pi have to be told how long an answer and a conversation may be. The settings below allow 32,000 tokens per answer, because [reasoning counts towards that](api.md#reasoning), and 131,072 for the conversation. For this the server needs more room than usual:
  `dory serve --context 131072`. A conversation of more than 65,536 tokens then takes 8 GB of memory, not 4, and it gets slower: at 72,000 tokens the model wrote 32 tokens per second with 4 loops on an M3 Max, about half as many as usual.
  On a Mac with less than 32 GB leave `--context` out and write 65536 instead of 131072. For pi, these limits were tested with version 0.74.0.
- This is a model of 4 billion parameters. It does small, clear tasks well. Do not expect it to work through a large repository alone.

## Programs that know dory2-metal

These have a setting of their own for it, so there is no address to type:

| Program | Choose | Since |
|---|---|---|
| [Fabric](https://github.com/danielmiessler/Fabric) | vendor `Dory2-Metal` in `fabric --setup` | 1.4.650 |
| [DeepChat](https://github.com/ThinkInAIXYZ/deepchat) | provider `dory2-metal` in the settings | 1.2.1 (now in beta) |
| [claude-mem](https://github.com/thedotmack/claude-mem) | `CLAUDE_MEM_OPENAI_COMPAT_PRESET=dory2-metal` | 17.20.9 |
| [MoneyPrinterTurbo](https://github.com/harry0703/MoneyPrinterTurbo) | provider `dory2-metal` in the settings, or `llm_provider = "dory2_metal"` | the release after 1.3.14 |

## Codex (0.180.0)

`~/.codex/config.toml`:

```toml
model = "dory2-4b"
model_provider = "dory2-metal"
model_context_window = 65536

[model_providers.dory2-metal]
name = "dory2-metal"
base_url = "http://127.0.0.1:8427/v1"
wire_api = "responses"
```

## Claude Code (2.1.358)

```bash
ANTHROPIC_BASE_URL=http://127.0.0.1:8427 ANTHROPIC_AUTH_TOKEN=none ANTHROPIC_MODEL=dory2-4b ANTHROPIC_DEFAULT_HAIKU_MODEL=dory2-4b-k1 CLAUDE_CODE_MAX_CONTEXT_TOKENS=65536 claude
```

## Claw (0.1.312)

```bash
OPENAI_BASE_URL=http://127.0.0.1:8427/v1 claw --model dory2-4b --permission-mode workspace-write prompt "Find and fix the bug in stats.py"
```

This one was tested on the Mac itself, where it repaired a small Python file in 39 seconds. [Claw's own guide](https://github.com/ultraworkers/claw-code/blob/main/docs/local-openai-compatible-providers.md#dory2-metal-apple-silicon) has a section on dory2-metal.

## opencode (1.19.6)

Start the server with `dory serve --context 131072`. `~/.config/opencode/opencode.json`, then `opencode --model dory2-metal/dory2-4b`:

```json
{
  "$schema": "https://opencode.ai/config.json",
  "small_model": "dory2-metal/dory2-4b-k1",
  "provider": {
    "dory2-metal": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "dory2-metal",
      "options": { "baseURL": "http://127.0.0.1:8427/v1" },
      "models": {
        "dory2-4b": { "name": "Dory2.0-4B", "limit": { "context": 131072, "output": 32000 } },
        "dory2-4b-k1": { "name": "Dory2.0-4B, 1 loop", "limit": { "context": 131072, "output": 1024 } }
      }
    }
  }
}
```

`small_model` writes the title of a conversation, and does so at once, because 1,024 tokens are [too few for reasoning](api.md#reasoning). Without it opencode asks `dory2-4b` for the title, too, and the first answer has to wait until the model has finished reasoning about that: 39 seconds in one test, more than 80 in another.

## goose (1.64.0)

```bash
GOOSE_PROVIDER=openai GOOSE_MODEL=dory2-4b OPENAI_HOST=http://127.0.0.1:8427 OPENAI_API_KEY=none goose session
```

## pi (1.12.0)

Start the server with `dory serve --context 131072`. `~/.pi/agent/models.json`, then `pi --provider dory2-metal --model dory2-4b`:

```json
{
  "providers": {
    "dory2-metal": {
      "baseUrl": "http://127.0.0.1:8427/v1",
      "api": "openai-completions",
      "apiKey": "none",
      "models": [{ "id": "dory2-4b", "reasoning": true, "contextWindow": 131072, "maxTokens": 32000 }]
    }
  }
}
```

## Qwen Code (0.31.1)

```bash
OPENAI_BASE_URL=http://127.0.0.1:8427/v1 OPENAI_API_KEY=none OPENAI_MODEL=dory2-4b qwen --auth-type openai
```

## aider (0.86.2)

```bash
OPENAI_API_BASE=http://127.0.0.1:8427/v1 OPENAI_API_KEY=none aider --model openai/dory2-4b
```

## mini-swe-agent (3.1.0)

```bash
OPENAI_API_KEY=none MSWEA_COST_TRACKING=ignore_errors mini-swe-agent --model openai/dory2-4b -c mini.yaml -c model.context_window=65536 -c model.model_kwargs.api_base=http://127.0.0.1:8427/v1
```

## llm (0.38)

`extra-openai-models.yaml`, in the folder that `dirname "$(llm logs path)"` prints, then `llm -m dory2 "..."`:

```yaml
- model_id: dory2
  model_name: dory2-4b
  api_base: http://127.0.0.1:8427/v1
  supports_tools: true
  supports_schema: true
```

## avante.nvim (main of 2026-12-27)

In the options of `require("avante").setup`:

```lua
provider = "dory2-metal",
providers = {
  ["dory2-metal"] = {
    __inherited_from = "openai",
    endpoint = "http://127.0.0.1:8427/v1",
    model = "dory2-4b",
    context_window = 65536,
    api_key_name = "",
  },
},
```

Tested on the Mac itself, where it found and repaired a mistake in a small Python file in about a minute.

## GPT Researcher (main of 2026-12-26)

`.env`:

```env
OPENAI_BASE_URL=http://127.0.0.1:8427/v1
OPENAI_API_KEY=none
FAST_LLM=openai:dory2-4b-k1
SMART_LLM=openai:dory2-4b-k4
STRATEGIC_LLM=openai:dory2-4b-k4
CONTEXT_FILTER=keyword
RETRIEVER=duckduckgo
```

The server has no embedding model, and `CONTEXT_FILTER=keyword` needs none. DuckDuckGo needs no key, but `pip install ddgs`. Tested on the Mac itself: a report of 1,666 words from eight sources took 14 minutes, while another job used the same GPU.

## qsv (30.0.0)

`describegpt` writes descriptions, data dictionaries and tags for CSV files, and answers questions about them:

```bash
qsv describegpt data.csv --description --tags -u http://localhost:8427/v1 --model dory2-4b --addl-props '{"reasoning_effort": "low"}'
```

With `--sql-results` the model often leaves out the mark by which qsv recognises a query. Then qsv prints the query instead of running it.

## Subtitle Edit (seconv, main of 2026-12-26)

```bash
seconv movie.srt subrip --translate-to:de --translate-engine:openai-compatible --translate-url:http://localhost:8427/v1/chat/completions --translate-model:dory2-4b
```

English is the only language that NVIDIA lists for this model, so check the result: 10 of 60 simple subtitles translated from English into German, Chinese, Japanese, Spanish and French contained a mistake. Tested on the Mac itself.

## Anything else

| A program that knows | Address |
|---|---|
| OpenAI | `http://127.0.0.1:8427/v1` |
| Anthropic | `http://127.0.0.1:8427` |
| Ollama | `http://127.0.0.1:8427` |

A program in a Docker container reaches the Mac at `http://host.docker.internal:8427`; with Docker Desktop and Colima this works without `--host`.

- **"there is no model ..."**: the program asks for a name of its own. `dory serve --alias gpt-4o-mini` accepts that name, too.
- **"pages from chrome-extension://... may not use this server"**: the program is a browser extension. Start the server with the command that the message names.
- **The answer breaks off and ends with `length`**: the program allows too few tokens. Raise its limit.
- **There is no reasoning**: the program allows less than 2,048 tokens, [too few for it](api.md#reasoning). Raise its limit, let it ask for reasoning, or start the server with `--think-limit 500`.
- **The answer is empty and ends with `length`**: that was so before version 0.1.3. `dory --version` tells which one you have.
- **The answer takes long to start**: the program does not show the reasoning. Try `dory serve --brief`, which keeps it short, `dory2-4b-k2`, or `dory serve --think-limit 1500`.
