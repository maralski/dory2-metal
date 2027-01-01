# Changelog

## 0.4.0 (2027-01-01)

- Tool calls come while the model writes them, in the streams of Chat Completions, Responses and Messages: first which tool it is, then its arguments as pieces of JSON text. Coding agents that show this, such as pi, now let a file grow on the screen. Before,
  a call came as a whole at its end, and pi showed nothing but "Working..." for the 37 seconds in which the model wrote a file of 230 lines. Answers without a stream and Ollama's API have not changed. [More about it](docs/api.md#tool-calls).
- In the Swift package, `Assistant.Output` has two new cases for this, `calling` and `arguments`. `call` still brings the whole call at its end, so a program that does not show calls early can ignore them, but a `switch` over all cases has to name them. If you
  have written a `Backend` of your own for `DoryServer`, it has to send both before `call`, because the server's streams take the call from them now.
- If `max_tokens` or the end of the context stops the model in the middle of a tool call, the answer says so: it ends with `length`, `max_tokens` or `incomplete`, and the JSON text of the call stays unfinished, as with OpenAI and Anthropic. Before, the server completed
  the JSON text and reported a whole call, so an agent could write a file that ends in the middle without knowing it. Codex and Claude Code do not run such a call. pi up to version 0.80.3 does, whatever the server says, but not with `dory launch pi`.
  [More about it](docs/api.md#tool-calls).
- In the Swift package, a call that the limit cuts off is announced with `calling`, but its `call` never comes, and the answer ends with `limit`, not with `calls`. A `Backend` of your own should do the same.
- Tool calls have the form that the tool asks for, because words that would break it are ruled out while the model writes: only tools and parameters that exist, all that are required, and lists and objects as JSON that fits their schema, except where the
  model has no value that fits. Before, the list of changes that pi's `edit` takes was often broken; pi refused the call, and the model made the same mistake again. In 48 sessions with small editing tasks (12 different ones, without reasoning), pi refused
  64 of 126 edits for their form before and 2 of 68 now. 34 files were right in the end, 25 before, after 220 turns instead of 375. In 78 single requests for two changes to public code, 39 answers were right, 17 before. The content can still be wrong: pi
  refused 14 of the 68 edits because the text to replace was not in the file or two edits overlapped (5 of 126 before). Without a call, answers take as long as before; a call with a long list can take a little longer with 4 loops.
  [What is guaranteed, and what is not](docs/api.md#the-form-of-tool-calls).
- In the lists and objects of a call, the server puts in most of what the model forgets: the backslash before a quote inside a text, the quote that ends a text, and the last brackets.
- The server does not make up what the model does not know. If the model writes `null` for a value that it does not have, that is what arrives, even if the schema does not allow it. Where the schema asks for a number, what the model writes stays as it is: a
  calculation such as `3 * 24`, which makes a string of the whole list, 2.5 in place of a whole number, or 35 if only 15, 30 and 60 are listed. So does a word that is not listed, such as Saturday where the schema lists the days from Monday to Friday. And a
  list ends where the model ends it, even if the schema asks for more items. All of this is as before. A program can refuse it, while a value made up to fit the schema would look right.
- In the lists and objects of a call, a value that the model only spells in another way arrives as the schema lists it, such as `High` as `high` or `"15"` as 15. `None`, `True` and `False`, as in Python, arrive as `null`, `true` and `false`. Before, these three
  made a string of the whole list.
- A list or an object that the tool's schema describes with a `$ref` next to `null`, as pydantic does for optional models, reaches the program as such. Before, it came as a string.
- Values that the tool's schema lists without a `type` reach the program as what they are. Before, null came as the string `"None"` with `{"enum": ["a", "b", null]}`, which is what pydantic writes for `Literal["a", "b", None]`, 5 came as `"5"` with
  `{"const": 5}`, and `[1, 2]` came as a string with `{"enum": [[1, 2], "all"]}`. What the schema allows as a string stays one: `none` is still the word in `["none", "auto", null]`. Nothing changes where a `type` stands next to the `enum` or `const`.
- When the limit for reasoning strikes in the middle of a tool call, the call stays as the model writes it. Before, `dory` wrote "I have thought about this for long enough, so I will answer now." into it, and an agent could write a file with that sentence in it. This
  needs a call that the model begins before it has ended its reasoning, and that was only seen when it was provoked: in the first 1,100 tokens of 50 answers to requests like those of pi, Codex and Claude Code, the model never did it by itself. Such a call now ends the
  reasoning, and what follows it counts as the answer.
- An answer in a JSON format can use every word of an `enum`. Before, only the first 64 could be written: with a list of 249 countries, the model had to put another country in place of any of the other 185, the answer looked right, and nothing reported it. The same
  happened to the members of an `anyOf` or `oneOf` after the 64th. Now there is no limit for constants, and up to 256 kinds of objects and as many of lists are followed. A schema with more is refused with status 400, and an answer in which choices within choices
  multiply to more than that ends with an error. [What is enforced](docs/api.md#json-schema).
- An answer in a JSON format begins with its JSON. Before, if the question did not say that JSON is wanted, the model often wrote line breaks first, up to 60 tokens of them: it would rather begin with a sentence, and white space was the likeliest thing that the
  format allowed. Chat programs never got to see them, but they took time and counted towards `max_tokens`. Inside the JSON, line breaks no longer pile up either where the model wants something that the schema rules out. Without reasoning, 160 of 528 answers to 66
  questions began with such tokens, 27 on average, and now none does. All answers together have 15 % fewer tokens and are as good as before: 398 are right, 388 before. With reasoning, it was 6 of 99 answers, and now none; 74 are right, 73 before.
- If a request has tools and a JSON format, the model can call a tool before it answers. Before, it missed the chance: the line break that it writes before a call counted as the beginning of the JSON and ruled the call out, so the model made up what the tool would have
  said. Of 96 answers to 11 questions that need a tool, 93 now begin with the call, before none. Of 96 answers to 11 questions that do not need one, none does now, before 14.

## 0.3.0 (2026-12-31)

- `dory launch pi` starts a coding agent that works with the model on this Mac, in the current folder, with a server that ends together with it. It knows opencode, pi, Claude Code, Codex, goose, Qwen Code, aider, Claw and mini-swe-agent, and
  `dory launch` says which of them are installed. The agent's own settings are not changed. What stands after the name goes to the agent, and options for the model stand before it, as in `dory launch --brief codex exec "Fix the failing test"`. `--show` prints
  the command and the settings instead, to use by hand. [More about it](README.md#use-it-with-a-coding-agent).
- `dory serve` and `dory launch` take `--temperature` and `--top-p`, for programs that do not set them, such as pi. Before, `dory serve` accepted both without any effect. In the Swift package they are `DoryServer.Settings.temperature` and `topP`.
- The model may reason for up to 32,768 tokens before it has to answer, not 8,192. In [the benchmarks](BENCHMARKS.md#reasoning-limit), 41 of 224 tasks had reached the old limit. With the new one the reasoning ends by itself in 39 of them, and 35 answers are
  right instead of 19. Where it ends within 8,192 tokens, nothing changes. Reasoning that goes round in circles now takes about ten minutes on an M3 Max before the model answers, not two or three. `--think-limit 8192` brings the old limit back, for
  `dory` and for `dory serve`. In the Swift package it is `DoryServer.Settings.mostReasoning`.
- The settings for opencode and pi in [docs/clients.md](docs/clients.md) allow 32,000 tokens per answer, not 16,384, and a conversation of 131,072 tokens, not 65,536, with `dory serve --context 131072`. Reasoning counts towards the tokens of an answer, so with the old
  settings long reasoning can leave as few as 1,024 for the answer itself. opencode also gets `dory2-4b-k1` for the titles of conversations. Without that, its first answer has to wait until the model has finished reasoning about the title. If you use these settings,
  change yours, too.

## 0.2.1 (2026-12-30)

- `/new` and `/clear` in `dory chat` clear the screen, too, and begin again with the lines that say what answers. Before, the old conversation stayed there, although the model had forgotten it. What has scrolled out of the window can still be found
  above, as after Control-L.

## 0.2.0 (2026-12-30)

- Answers in the terminal look as they should: bold text, lists, tables, code, quotes, links and formulas instead of the marks of Markdown and LaTeX, also while they are being written. This goes for `dory chat` and for a single question. Files and
  pipes get what the model wrote, as before, and `--plain` keeps it in the terminal, too.
- `dory chat` has a real input line, with the keys of a shell: moving and deleting by words, undo, earlier questions with the arrow up and Control-R, several lines, and pasted text as one piece. Questions can be typed while the model still answers. `/`
  lists the commands, among them `/loops`, `/think`, `/copy` and `/stats`, which work without a new start. The reasoning is folded away when the answer begins, and Control-O shows it. Questions are kept in `~/.dory2/history`, apart from those that begin
  with a space.
- The chat says what answers: the weights that were really loaded, the loops, and how much the model reasons. If `--model` names a folder with other weights than `--weights` asks for, it says so, and it names options that have no effect in a chat. In the Swift
  package it is `Assistant.weights`.
- `--stats` has a new form that names the weights, too, with colours in a terminal: `261 tokens at 45/s · 30 read in 0.35 s · 4 loops · 4-bit weights`. After a second question, `34 of 1,234 read` means that the model knew the rest already.
- `dory bench` draws a table that fills up while it measures, with headings that say what each number is. A file or a pipe gets the same as aligned text, with a line for each number of loops. What it measures has not changed.
- `dory serve --brief` keeps the reasoning short for programs that do not say how much the model should reason, as `dory --brief` does for one question. Before, the server took the option and ignored it. A request can still ask for normal
  reasoning with an effort of `medium` or above. In the Swift package it is `DoryServer.Settings.briefly`.
- With short reasoning, the next question of a conversation no longer makes the model read the one before again. NVIDIA's format asks for short reasoning right after the last question and nowhere else, so the model's state is now also remembered
  where that question ends. After a question with 3,400 tokens, the first word of the next answer came after 0.5 to 0.7 s instead of 10 to 17 s with 4 loops. This goes for `dory --brief`, `dory serve --brief` and an effort of `low`.
- `dory serve` and `dory chat` get ready for the next question while nobody asks anything. A new question changes how the turn before it is written down, so the last answer has to be read again, and after tool calls often everything that the tools
  returned. That now starts a second after the answer, not when the question comes, and a request that comes earlier interrupts it. After tool calls with 4,600 tokens of results, the first word of the next answer came after 1 s instead of 19 s with
  4 loops, as there was enough time in between. The price: a program that sends the same prompt with tool results again, for another answer, has to wait until they are read once more. In the Swift package it is `Assistant.Request.goesOn`, off by default.
- `brew upgrade` offers new versions to everybody now. A Homebrew from before August 2026 (older than 6.0.14) took the 64 of "arm64" in the file name for the version. No version since was higher than 64, so those who installed with it were
  never offered an update. If `brew list --versions dory2-metal` shows `64`, run `brew update` and then `brew upgrade dory2-metal` once: that replaces "64" with the current version, and from then on updates come as usual.

## 0.1.9 (2026-12-27)

- Prose is written faster, by about 4 to 12 % depending on the text: where thousands of words could come next, only the likeliest 512 are sorted now. Code and plain explanations gain little or nothing, as few words fit there. The answers stay exactly the same.
- Long prompts are read a little faster, by about 5 to 7 %, as the GPU no longer copies the weights before it uses them.

## 0.1.8 (2026-12-27)

- Long prompts are read faster: by about 35 to 40 % with 2 to 4 loops and by about 20 % with one, measured with 2,200 tokens. The model now reads 128 tokens per call, not 32, works out what follows only at the end of the prompt, and the GPU fetches the
  weights once for 64 tokens. Prompts below 128 tokens gain little. Accuracy, writing speed and the memory that is needed stay the same.

## 0.1.7 (2026-12-27)

- Names given with `dory serve --alias` are now in the lists of models (`/v1/models` and `/api/tags`), too: some programs look for their model there before they ask anything, qsv for one. An alias that ends in `:latest` works as well.

## 0.1.6 (2026-12-27)

- Programs that wait only a minute or two for news no longer give up on an answer that they get as a whole, not as a stream. After ten silent seconds the server sends the headers and then blank lines, which JSON may start with, until the
  answer is there. Streams already gave such signs of life. Tested with the SDKs of OpenAI, Anthropic and Ollama.
- A request that is too long, or asks for a schema that cannot be followed, is refused at once, also while another answer is being written.

## 0.1.5 (2026-12-27)

- Agents that end every prompt with one or two messages about the state of things, and replace them in the next prompt, no longer make the model read the whole conversation again at every step. The model's state is now remembered before each of the
  last three messages, not only before the last one.
- Long conversations are remembered while a program asks something else in between. Before, all remembered conversations had to share 2 GB, too little for 27,000 tokens with 4 loops; now it is an eighth of the Mac's memory. And when a place is needed,
  the conversation that is quickest to read again goes, not the oldest one.
- The answer to web pages and browser extensions that may not use the server names the command that allows them.

## 0.1.4 (2026-12-26)

- `dory serve --think-limit N` lets the model reason in answers with a limit below 2,048 tokens, too, as `dory --think-limit N` does. In 0.1.3 the server answered such requests at once in any case.

## 0.1.3 (2026-12-26)

- Reasoning no longer uses up `max_tokens`. A request that allows less than 2,048 tokens and does not mention reasoning is answered at once, and otherwise half of the limit, at most 1,024 tokens, is kept for the answer. Before, programs
  with a small limit got empty answers. `dory --max-tokens` follows the same rule, and `limit` in the Swift package keeps room for the answer, too.
- `/v1/models` says that the model reads and writes text and which parameters it takes, in the fields that OpenRouter uses (`architecture`, `supported_parameters`). Programs such as SurfSense read them to tell what a model is for.

## 0.1.2 (2026-12-26)

- `null` in a request means that the field was not given, in all APIs. Before, requests with `"tools": null`, `"stop": null` and the like were refused, which some programs send, PrivateGPT among them.

## 0.1.1 (2026-12-26)

- `/v1/models` says what the model can do (`capabilities`, `context_window`, `display_name`, `root`), so that programs need not ask.
- Streams send a sign of life after 10 silent seconds, for example while a request waits behind others or while a tool call is written. Many programs give up after a minute or two of silence.
- An error in the middle of a stream arrives as an `error` event.
- Compiles with Swift 6.3 (Xcode 26) as well as 6.4.

## 0.1.0 (2026-12-26)

First release.

- NVIDIA Nemotron-Labs Dory2.0-4B on the GPU of Macs with Apple silicon, in Swift and Metal, without dependencies.
- 1 to 4 loops, chosen for each request.
- `dory`: ask, chat, serve, pull, convert, bench.
- An API server for OpenAI (Chat Completions, Responses, Completions), Anthropic (Messages) and Ollama.
- `DoryKit` and `DoryServer` as Swift packages.
- Weights with 8 or 4 bits, converted on the Mac from NVIDIA's files.
