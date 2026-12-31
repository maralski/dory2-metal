# /// script
# requires-python = ">=3.10"
# dependencies = ["openai>=2", "anthropic>=0.70", "ollama>=0.6"]
# ///
# Copyright 2026 Peter Marelas
# SPDX-License-Identifier: Apache-2.0
"""Uses a running `dory serve` through the official Python libraries of OpenAI, Anthropic and Ollama.

    uv run Verification/clients.py [http://127.0.0.1:8427]
"""
import json, sys, traceback
from anthropic import Anthropic, beta_tool
from ollama import Client
from openai import BadRequestError, LengthFinishReasonError, NotFoundError, OpenAI
from pydantic import BaseModel

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8427"
oai, ant, oll, M = OpenAI(base_url=BASE + "/v1", api_key="none"), Anthropic(base_url=BASE, api_key="none"), Client(host=BASE), "dory2-4b"
SCHEMA = {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}
QUESTION = "What is the weather in Oslo? Use the tool."
COLD = {"extra_body": {"temperature": 0}}                    # their library has no temperature any more, the server does
checks = []
def check(f): checks.append(f); return f
def grows(pieces, whole): assert len(pieces) > 2 and "".join(pieces) == whole, pieces       # a call comes while it is being written
LONG, FILE = "Write the numbers from 1 to 50 to numbers.txt, one per line. Use the tool.", {"type": "object", "properties": {"path": {"type": "string"}, "content": {"type": "string"}}, "required": ["path", "content"]}
def half(s):                                                 # of a call that max_tokens cut off, there is only the beginning, and its JSON text is not closed
    assert s.startswith('{"') and '"content":"1' in s, s
    try: json.loads(s)
    except ValueError: return
    raise AssertionError(s)
class City(BaseModel):
    name: str
    country: str
    population: int

@check
def openai_chat():
    r = oai.chat.completions.create(model=M, messages=[{"role": "user", "content": "What is 6 times 7? Only the number."}], temperature=0)
    assert "42" in r.choices[0].message.content and r.choices[0].finish_reason == "stop" and r.usage.completion_tokens_details.reasoning_tokens > 0
@check
def openai_chat_stream():
    with oai.chat.completions.stream(model=M, messages=[{"role": "user", "content": "Count from 1 to 5."}], reasoning_effort="none", temperature=0) as s:
        for _ in s: pass
        assert "5" in s.get_final_completion().choices[0].message.content
@check
def openai_chat_tools():
    tools = [{"type": "function", "function": {"name": "get_weather", "description": "Weather in a city", "parameters": SCHEMA}}]; talk = [{"role": "user", "content": QUESTION}]
    m = oai.chat.completions.create(model=M, messages=talk, tools=tools, temperature=0).choices[0]; assert m.finish_reason == "tool_calls" and "Oslo" in json.loads(m.message.tool_calls[0].function.arguments)["city"]
    talk += [m.message, {"role": "tool", "tool_call_id": m.message.tool_calls[0].id, "content": "-7 degrees, snow"}]; assert "7" in oai.chat.completions.create(model=M, messages=talk, tools=tools, temperature=0).choices[0].message.content
    with oai.chat.completions.stream(model=M, messages=talk[:1], tools=tools, tool_choice="required", temperature=0) as s:
        pieces = [e.arguments_delta for e in s if e.type == "tool_calls.function.arguments.delta"]; a = s.get_final_completion().choices[0].message.tool_calls[0].function.arguments; assert "Oslo" in a; grows(pieces, a)
@check
def openai_chat_cut_off():
    ask = dict(model=M, messages=[{"role": "user", "content": LONG}], tools=[{"type": "function", "function": {"name": "write", "description": "Writes a file", "parameters": FILE}}], temperature=0, max_tokens=80)
    c = oai.chat.completions.create(**ask).choices[0]; assert c.finish_reason == "length"; half(c.message.tool_calls[0].function.arguments)
    parts = [p.choices[0] for p in oai.chat.completions.create(**ask, stream=True)]; assert parts[-1].finish_reason == "length"; half("".join(t.function.arguments for p in parts for t in p.delta.tool_calls or []))
    try:
        with oai.chat.completions.stream(**ask) as s: [e for e in s]; s.get_final_completion()
    except LengthFinishReasonError: return                   # this part of the library looks at the reason by itself
    raise AssertionError("took half a call for a whole one")
@check
def openai_chat_parse():
    c = oai.chat.completions.parse(model=M, messages=[{"role": "user", "content": "Describe the city of Lyon."}], response_format=City, temperature=0).choices[0].message.parsed; assert c.name == "Lyon" and c.country == "France"
@check
def openai_completion(): assert "Paris" in oai.completions.create(model=M, prompt="The capital of France is", temperature=0, max_tokens=8).choices[0].text
@check
def openai_responses():
    a = oai.responses.create(model=M, input="My name is Ada. Remember it.", instructions="Answer in one sentence.", temperature=0); assert a.status == "completed" and a.output_text
    b = oai.responses.create(model=M, input="What is my name?", previous_response_id=a.id, temperature=0); assert "Ada" in b.output_text and b.usage.input_tokens > a.usage.input_tokens
@check
def openai_responses_stream():
    with oai.responses.stream(model=M, input="Count from 1 to 5.", reasoning={"effort": "low"}, temperature=0) as s:
        kinds = [e.type for e in s]; r = s.get_final_response(); assert "5" in r.output_text and "response.output_text.delta" in kinds and "response.reasoning_text.delta" in kinds
@check
def openai_responses_tools():
    tools = [{"type": "function", "name": "get_weather", "description": "Weather in a city", "parameters": SCHEMA, "strict": False}]
    with oai.responses.stream(model=M, input=QUESTION, tools=tools, temperature=0) as s:
        pieces = [e.delta for e in s if e.type == "response.function_call_arguments.delta"]; r = s.get_final_response()
    call = next(o for o in r.output if o.type == "function_call"); grows(pieces, call.arguments); talk = [{"role": "user", "content": QUESTION}] + [o.model_dump(exclude_none=True) for o in r.output] + [{"type": "function_call_output", "call_id": call.call_id, "output": "-7 degrees, snow"}]
    assert "7" in oai.responses.create(model=M, input=talk, tools=tools, temperature=0).output_text
@check
def openai_responses_cut_off():
    ask = dict(model=M, input=LONG, tools=[{"type": "function", "name": "write", "description": "Writes a file", "parameters": FILE, "strict": False}], temperature=0, max_output_tokens=80)
    with oai.responses.stream(**ask) as s: last = [e for e in s][-1]
    assert last.type == "response.incomplete"
    for r in [oai.responses.create(**ask), last.response]: assert r.status == r.output[-1].status == "incomplete" and r.incomplete_details.reason == "max_output_tokens"; half(r.output[-1].arguments)
    assert oai.responses.create(model=M, input="Thank you.", previous_response_id=r.id, temperature=0).status == "completed"
@check
def openai_responses_parse(): assert oai.responses.parse(model=M, input="Describe the city of Lyon.", text_format=City, temperature=0).output_parsed.country == "France"
@check
def openai_errors():
    for error, change in [(NotFoundError, {"model": "gpt-4o"}), (BadRequestError, {"temperature": 99})]:
        try: oai.chat.completions.create(**{"model": M, "messages": [{"role": "user", "content": "hi"}], **change}); assert False
        except error as e: assert e.body["message"]
@check
def openai_models(): assert [m.id for m in oai.models.list()][0] == M and oai.models.retrieve(M).id == M

@check
def anthropic_message():
    r = ant.messages.create(model=M, max_tokens=2000, system="Answer with one number.", messages=[{"role": "user", "content": "6 times 7?"}], **COLD); assert "42" in r.content[0].text and r.stop_reason == "end_turn"
    r = ant.messages.create(model=M, max_tokens=4000, messages=[{"role": "user", "content": "6 times 7?"}], thinking={"type": "enabled", "budget_tokens": 1024}); assert [b.type for b in r.content] == ["thinking", "text"]
@check
def anthropic_stream():
    with ant.messages.stream(model=M, max_tokens=2000, messages=[{"role": "user", "content": "Count from 1 to 5."}], thinking={"type": "enabled", "budget_tokens": 1024}) as s:
        assert "5" in "".join(s.text_stream) and s.get_final_message().usage.output_tokens > 5
@check
def anthropic_tools():
    tools = [{"name": "get_weather", "description": "Weather in a city", "input_schema": SCHEMA}]; talk = [{"role": "user", "content": QUESTION}]
    with ant.messages.stream(model=M, max_tokens=2000, messages=talk, tools=tools, **COLD) as s: pieces = [e.partial_json for e in s if e.type == "input_json"]; r = s.get_final_message()
    use = next(b for b in r.content if b.type == "tool_use"); grows(pieces, json.dumps(use.input, separators=(",", ":"))); assert r.stop_reason == "tool_use" and "Oslo" in use.input["city"]
    talk += [{"role": "assistant", "content": r.content}, {"role": "user", "content": [{"type": "tool_result", "tool_use_id": use.id, "content": "-7 degrees, snow"}]}]; assert "7" in ant.messages.create(model=M, max_tokens=2000, messages=talk, tools=tools, **COLD).content[-1].text
@check
def anthropic_cut_off():
    ask, ran = dict(model=M, max_tokens=80, messages=[{"role": "user", "content": LONG}], **COLD), []; tools = [{"name": "write", "description": "Writes a file", "input_schema": FILE}]
    r = ant.messages.create(**ask, tools=tools); assert r.stop_reason == "max_tokens" and r.content[-1].type == "tool_use" and r.content[-1].input == {}
    with ant.messages.stream(**ask, tools=tools) as s: half("".join(e.partial_json for e in s if e.type == "input_json")); r = s.get_final_message()
    assert r.stop_reason == "max_tokens" and r.content[-1].type == "tool_use" and "content" not in r.content[-1].input
    @beta_tool
    def write(path: str, content: str) -> str:
        """Writes a file"""
        ran.append(path); return "done"
    assert ant.beta.messages.tool_runner(**ask, tools=[write]).until_done().stop_reason == "max_tokens" and not ran
@check
def anthropic_count(): assert ant.messages.count_tokens(model=M, messages=[{"role": "user", "content": "Hello"}]).input_tokens > 5

@check
def ollama_chat():
    r = oll.chat(M, [{"role": "user", "content": "6 times 7? Only the number."}], options={"temperature": 0}); assert "42" in r.message.content and r.message.thinking and r.eval_count > 0
    assert "5" in "".join(p.message.content or "" for p in oll.chat(M, [{"role": "user", "content": "Count from 1 to 5."}], stream=True, think=False, options={"temperature": 0}))
@check
def ollama_tools():
    def get_weather(city: str) -> str:
        """Weather in a city"""
    r = oll.chat(M, [{"role": "user", "content": QUESTION}], tools=[get_weather], options={"temperature": 0}); assert "Oslo" in r.message.tool_calls[0].function.arguments["city"]
    r = oll.chat(M, [{"role": "user", "content": QUESTION}, r.message, {"role": "tool", "tool_name": "get_weather", "content": "-7 degrees, snow"}], tools=[get_weather], options={"temperature": 0}); assert "7" in r.message.content
@check
def ollama_cut_off():
    def write(path: str, content: str) -> str:
        """Writes a file"""
    ask = dict(model=M, messages=[{"role": "user", "content": LONG}], tools=[write], think=False, options={"temperature": 0, "num_predict": 80})
    for parts in [[oll.chat(**ask)], list(oll.chat(**ask, stream=True))]: assert parts[-1].done_reason == "length" and not any(p.message.tool_calls for p in parts)
@check
def ollama_rest():
    assert City.model_validate_json(oll.generate(M, "Describe the city of Lyon.", format=City.model_json_schema(), think=False, options={"temperature": 0}).response).country == "France"
    assert oll.list().models[0].model.startswith(M) and "tools" in oll.show(M).capabilities and oll.ps().models

bad = 0
for f in checks:
    try: f(); print("ok     ", f.__name__, flush=True)
    except Exception: bad += 1; print("FAILED ", f.__name__, "\n" + traceback.format_exc(limit=-3), flush=True)
print(f"{len(checks) - bad} of {len(checks)} passed"); sys.exit(bad > 0)
