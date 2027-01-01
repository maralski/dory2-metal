# The APIs

`dory serve` answers at `http://127.0.0.1:8427`. All APIs share one model, one answer at a time.

## Models and loops

`GET /v1/models` lists `dory2-4b`, which uses the number of loops the server was started with (`--loops`, default 4), and `dory2-4b-k1` to `dory2-4b-k4`. A request can also say
`"loops": 2`, or `"vllm_xargs": {"num_loops": 2}` as with NVIDIA's own server. An unknown model name gets the status 404; `--alias NAME` adds a name, also to the list of models, for programs that insist on one.

## Reasoning

The model writes out its reasoning first, and the APIs return it apart from the answer. NVIDIA trained three ways:

| | OpenAI `reasoning_effort` / `reasoning.effort` | Anthropic | Ollama `think` |
|---|---|---|---|
| none | `none`, `minimal` | the default | `false` |
| short | `low` | `thinking` with `output_config.effort: "low"` | `"low"` |
| normal | `medium` and above, the default | `thinking` enabled or adaptive | `true`, the default |

In Chat Completions, `reasoning: {"enabled": false}`, `thinking: {"type": "disabled"}`, `enable_thinking: false` and `chat_template_kwargs.enable_thinking: false` turn it off, too.

`dory serve --brief` keeps the reasoning short wherever a request does not say how much the model should reason. An effort of `medium` or above still gets the normal way, and nothing changes where the model does not reason.

A new question changes how the turn before it is written down. NVIDIA's format drops the reasoning, and asks for short reasoning in the last question only. So the model has to read the last answer again, and often all tool calls and results since the
previous question, too: with short reasoning always, with normal reasoning if the program sends it back. The server does that in advance, as soon as it has had nothing to do for a second, so that the new question need not wait for it. A request that
comes earlier interrupts the reading, and the server goes on with it afterwards. What came after the last question is then known in its new form only: a program that sends the same prompt with tool results again, for another answer, has to wait
until they are read once more.

Reasoning counts towards `max_tokens`, so half of that, at most 1,024 tokens, is always kept for the answer. Where a request allows less than 2,048 and does not mention reasoning, the model answers at once, also with `--brief`: reasoning that has to break off
half-way does more harm than good, and a program that asks for a title in 12 tokens gets one. With less than 64 it answers at once in any case.

`dory serve --think-limit N` lets the model reason in such short answers, too, for at most N tokens and never more than half of what the request allows. That takes longer, but it is more careful where the answer comes first and the
explanation after it.

Now and then the model goes round in circles instead of answering, at worst until the context is full, so the server makes it answer after 32,768 tokens of reasoning, about ten minutes on an M3 Max. `--think-limit N` changes that number, too, and 0 removes the limit. A request can ask for less with `thinking.budget_tokens` (Anthropic), `thinking_budget`, `thinking_budget_tokens` or `reasoning.max_tokens`.

## Temperature

A request that names no `temperature` or `top_p` gets 1 and 0.95, as NVIDIA recommends. pi, for example, names none. `dory serve --temperature 0` and `--top-p` give such requests other values, and `dory launch` takes both options, too. With 0 the model always
takes the likeliest word, which spares it slips in code [when it does not reason](clients.md#without-reasoning).

## OpenAI

| | Supported | Refused with status 400 |
|---|---|---|
| `POST /v1/chat/completions` | streaming, tools, `tool_choice`, `response_format` (`json_object`, `json_schema`), `stop`, `seed`, `temperature`, `top_p`, `top_k`, `min_p`, penalties, `logit_bias`, `stream_options.include_usage`, `chat_template_kwargs` | images and audio, `n` above 1, `logprobs` |
| `POST /v1/responses` | the same, `previous_response_id` (the last 200 answers, in memory only), `instructions`, all streaming events for text, reasoning and function calls | item references |
| `POST /v1/completions` | one or several prompts as text or tokens, `echo`, streaming | `suffix`, `logprobs`, `n` above 1 |
| `GET /v1/models` | | |

Reasoning is in `reasoning_content` (Chat Completions) or in items of the type `reasoning` (Responses; a request with `reasoning.summary` gets it as the summary, all of it). Send it back with the conversation: the model was trained to see it while it uses tools.
Tools that OpenAI runs itself, such as web search, are left out. `parallel_tool_calls: false` has no effect.

## Anthropic

`POST /v1/messages` with streaming, `system`, tools, `tool_choice`, `thinking`, `stop_sequences`, `output_config.format`, and `POST /v1/messages/count_tokens`. Image blocks are refused. `temperature`, `top_p` and
`top_k` work, although Anthropic's own API has dropped them. `cache_control` is accepted and unnecessary: what conversations share is always reused, and reported as `cache_read_input_tokens`.

## Ollama

`POST /api/chat` and `/api/generate` with streaming, `think`, `tools`, `format` (`json` or a schema) and `options` (`temperature`, `top_p`, `top_k`, `min_p`, `seed`, `stop`, `num_predict`, penalties, `loops`), `GET /api/tags`, `/api/ps`, `/api/version`,
`POST /api/show`. `num_ctx` is ignored; `dory serve --context` sets the length. Pulling and deleting models through the API is refused.

## Tool calls

In a stream, a tool call comes while the model writes it, so that an agent can show a file as it grows: first which tool it is, as soon as the model has named it, and then the arguments as pieces of JSON text.

| | The call begins | Its arguments | The call is complete |
|---|---|---|---|
| Chat Completions | `tool_calls` with an `index`, the `id` and the name | `tool_calls` with the same `index` and a piece of `arguments` | with the next `index` or the `finish_reason` `tool_calls` |
| Responses | `response.output_item.added` | `response.function_call_arguments.delta` | `response.function_call_arguments.done` and `response.output_item.done`, both with all arguments |
| Messages | `content_block_start` | `content_block_delta` with `input_json_delta` | `content_block_stop` |
| Ollama | | | one line with the whole call |

Texts come as the model writes them. Numbers, `true`, `false`, `null`, lists and objects come when they are complete, and so does a value that may still become one of them, because the tool's schema allows that or does not say what the value is. A text that
contains `</parameter>` or `</function>` pauses there: with these marks the model also ends a text and a call, so what follows waits until the next one shows that it belongs to the text.

All pieces of a whole call together are the JSON text that the same answer has without a stream, with one exception, possible only where a call is [left alone](#the-form-of-tool-calls): if the model writes a parameter twice, the last value counts, but the
pieces contain both, as the first one has already been sent. Most programs that read JSON take the last one, too. A call that has begun stays a call. Only if the model names no tool does what it wrote come as ordinary text.

**A call that was cut off.** `max_tokens` or the end of the context can stop the model in the middle of a call. Then the answer says so, and of this call there is only the beginning. Do not run it: an agent would write a file that ends in the middle.

| | How the answer ends | The call |
|---|---|---|
| Chat Completions | `finish_reason` is `length` | `arguments` is unfinished JSON text |
| Responses | `status` is `incomplete`, for the answer and for the call | `arguments` is unfinished JSON text, also in the two `done` events |
| Messages, stream | `stop_reason` is `max_tokens` | unfinished JSON text, and no `content_block_stop` |
| Messages, no stream | `stop_reason` is `max_tokens` | `input` is empty |
| Ollama | `done_reason` is `length` | missing |

This is also what OpenAI and Anthropic send. In the last two rows the arguments are an object, and half of them would look like all of them, so none are there. Calls before this one in the same answer are complete. If the limit strikes before the model has named the tool, there is nothing of the
call. A program that completes the JSON text by itself, for example to show a file as it grows, has to look at the end of the answer before it runs the call.

## JSON Schema

Enforced while the model writes: `type` (also several), `properties`, `required`, `additionalProperties`, `items`, `minItems`, `maxItems`, `enum`, `const`, `anyOf`, `oneOf` (treated like `anyOf`), `allOf` with one member, and `$ref` within the schema.

**Not enforced**, and not reported either: limits on values such as `pattern`, `format`, `minimum`, `maxLength` or `uniqueItems`, and `prefixItems`. Check these yourself. A schema that cannot be followed at all (a reference to another file, `allOf` with several members, a definition that contains itself without end) is
refused with status 400. Where an object names its `properties` and says nothing about `additionalProperties`, only the named ones are written. An answer that reaches `max_tokens` may stop in the middle of the JSON.

An answer has to fit its schema even where the model does not know a value or wants one that the schema rules out. Then something else comes that fits, and that looks right. So allow `null` where a value can be missing, for example with `"type": ["integer", "null"]`, list a word for
everything else in an `enum`, such as `other`, and ask for a number of items with `minItems` only where there are always that many.

An `enum` can have any number of words, and an `anyOf` or `oneOf` any number of constants. Everything else in it, such as objects, lists and what is behind a `$ref`, is followed one by one, up to 256 that begin with the same sign. A schema with more is refused with status 400, too. Choices
within choices multiply until something tells them apart: 20 kinds of objects that all begin with one of 20 other objects make 400. That shows only while the model writes, so the answer then ends with an error, not with JSON that only looks right. It helps if every kind of object begins with
the member that names it, such as `"kind": {"const": "circle"}`.

## The form of tool calls

A complete call has the form that the tool asks for, because words that would break it are ruled out while the model writes:

- It calls a tool of the request, only with parameters that this tool has, each of them once, and with all that are `required`.
- A parameter that has to be a list or an object, or `null` where that is allowed, is JSON that fits its schema, apart from values that the model does not have or that the schema does not know, and from lists that are too short; see below. What is enforced there and what is not is the same as under [JSON Schema](#json-schema).

This goes for all three APIs, for calls that `tool_choice` asks for and for those that the model decides on, also while it reasons. **Not guaranteed** is this:

- All other values are plain text, and the model is free in what it writes there. If the schema asks for a number, `true` or one of several words and the model writes something else, the program gets a string.
- In a list or an object, the model can write `null` for any value that it does not have, such as the year in which someone died who is still alive, even if the schema does not allow that.
- A list can have fewer items than `minItems` asks for. For someone who works on no day, an empty list of days arrives, and not one that the model had to fill with days. But it cannot have more than `maxItems` allows. What the model wants to add to a
  list that is full is missing then, or comes in another item.
- Where the schema asks for a number in a list or an object, what the model writes stays as it is. 2.5 arrives even if it has to be a whole number, and so does 35 if the schema only lists 15, 30 and 60. With a calculation such as `3 * 24`, or with `3 000`, the
  whole list or object arrives as a string. In all these cases, nothing is guaranteed for the rest of the call. A program can refuse such a value. If the server put in a number that fits, that would be wrong, too, but it would look right.
- Where the schema lists the values in a list or an object, with `enum`, `const` or `boolean`, the model can write one of its own. If the days from Monday to Friday are listed and the question is about Saturday, `Saturday` arrives, and not one of the
  listed days. If there can be only one day and the model writes a list of two, this list arrives. A listed value in another spelling arrives as it is listed: `High` as `high`, `In progress` as `in_progress`, and `"15"` as 15. But the model knows the
  list, too, and often picks a value from it although none is right. So list a word for everything else here as well, such as `other`.
- Some tools are left alone: those that also take parameters they do not name (`additionalProperties` is `true` or a schema, or there are no `properties`), and those whose schema cannot be followed, offers a choice between several objects, or says more than is enforced
  (`patternProperties`, `prefixItems` next to `items`, or one of `anyOf`, `oneOf`, `allOf` and `$ref` next to `properties`). Such a schema is no error here, as it is for the form of an answer. Where a list or an object can go on in more than 256 ways, for example with one of
  300 kinds of objects, the rest of the call is left alone. Any number of allowed words is fine.
- If a plain text contains `<parameter` itself, the rest of the call is left alone, because nobody can tell then where the text ends.
- Now and then, the model ends a list or an object too early. If only the brackets at the end are missing, the server puts them in. But sometimes nobody can tell which brackets belong to the last text: because the model stops inside of it, because it ends with one of the
  missing brackets, or because it lacks its quote and the last brackets are there twice. A refused call is better than a wrong text in a file, so the value then arrives as a string, which the program can refuse, and nothing is guaranteed for the rest of the call.

The form says nothing about the content, and there the model makes mistakes of its own. In the texts of such JSON, it often forgets the backslash before a quote or the quote that ends the text, and between two objects of a list the bracket before the comma.
What comes next shows what it meant. After a quote, a comma or a bracket shows that the text is over, and anything else that the quote is part of the text. If a text goes on with a comma or a bracket and then the next name, or the end of the value, its last quote is
missing. The server goes by that: it puts in what the model forgot, and leaves out a comma after the last item. This helps with most of these mistakes, not with all, so a program should still check a text before it uses it, for example whether the text to replace is in the
file.

## Long waits

A long text takes the model a minute or more to read, and requests wait for each other. Many programs give up when they hear nothing for that long, so after ten silent seconds the server gives signs of life: comments in a stream, and blank
lines before an answer that comes as a whole, which JSON allows. The status is 200 from then on, and an error after that comes as JSON with this status. That is rare: what is wrong with a request itself is reported at once, also while others are being answered.

## Security

See [SECURITY.md](../SECURITY.md). In short: `--host 0.0.0.0` opens the server to your network, so add `--api-key`. Web pages from elsewhere are refused unless `--allow-origin` names them.
