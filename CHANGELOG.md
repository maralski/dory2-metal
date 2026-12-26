# Changelog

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
