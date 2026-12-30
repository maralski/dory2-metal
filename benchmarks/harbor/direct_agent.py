# Copyright 2026 Peter Marelas
# SPDX-License-Identifier: Apache-2.0
"""A Harbor agent that asks the model once and saves its answer, without tools or a second try.

Harbor's versions of AIME, GPQA, LiveCodeBench and HumanEvalFix expect an agent that writes a file in the container. This one sends the task's own
instruction and a note about how to answer, and writes the last code block of the answer, or for questions with a short answer the content of the last
\\boxed{}, to the file that the task names. So the score is the model's, not that of an agent around it.

HumanEvalFix keeps its tests in the file to repair, and its check only runs that file. A file without them would always pass, so the task's own tests
are added to the end of whatever the model returns. The request and the whole answer, with the reasoning, are kept as an ATIF trajectory.
"""
import re
import shlex
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import override

import httpx
from harbor.agents.base import BaseAgent
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext
from harbor.models.trajectories import Agent, FinalMetrics, Metrics, Step, Trajectory

NOTE = """

---
You have no tools and cannot run anything here: answer in one message. Where the task asks you to create or change `{file}`, write the complete \
content of that file in a fenced code block at the end of your answer instead. The last code block of your answer is saved as `{file}`, and nothing else is."""


NOTE_BOXED = """

---
You have no tools and cannot run anything here: answer in one message. You cannot create `{file}` yourself. End your answer with what belongs in that \
file, and only that, inside \\boxed{{}}. The content of the last \\boxed{{}} is saved as `{file}`, and nothing else is."""


def target(instruction: str) -> str:
    """The file that the task wants."""
    if m := re.search(r"\bPython__\d+\.py\b", instruction):
        return "/workspace/" + m[0]
    return "/app/solution.py" if "solution.py" in instruction else "/app/answer.txt"


def extract(answer: str, file: str) -> str:
    """The last code block for a program, the content of the last \\boxed{} for anything else. Without one, nothing."""
    if file.endswith(".py"):
        blocks = re.findall(r"^[ \t]*```[^\n]*\n(.*?)^[ \t]*```[ \t]*$", answer, re.S | re.M)
        return blocks[-1] if blocks else ""
    boxed = re.findall(r"\\boxed\s*\{((?:[^{}]|\{[^{}]*\})*)\}", answer)
    text = boxed[-1].strip() if boxed else ""
    if m := re.fullmatch(r"\\(?:text|textbf|mathrm|mathbf)\{([^{}]*)\}", text):
        text = m[1].strip()
    return re.sub(r"^\(([A-D])\)$", r"\1", text)


def tests(instruction: str) -> str:
    """The tests of a HumanEvalFix task. They start at the left margin: python-119 has another `check` inside the function to repair."""
    return instruction[instruction.index("\ndef check("):instruction.index("IMPORTANT: You should ONLY")].strip() + "\n"


class DirectAgent(BaseAgent):
    def __init__(self, *args, api_base="http://127.0.0.1:8427/v1", max_tokens=34816, temperature=1.0, top_p=0.95, seed=0, extra=None, **kwargs):
        super().__init__(*args, **kwargs)
        self.api_base, self.body = api_base, {"max_tokens": max_tokens, "temperature": temperature, "top_p": top_p, "seed": seed, **(extra or {})}  # extra: further members of the request

    @staticmethod
    @override
    def name() -> str:
        return "direct"

    @override
    def version(self) -> str:
        return "1.1.1"

    @override
    async def setup(self, environment: BaseEnvironment) -> None:
        pass

    @override
    async def run(self, instruction: str, environment: BaseEnvironment, context: AgentContext) -> None:
        file = target(instruction)
        prompt = instruction.rstrip() + (NOTE if file.endswith(".py") else NOTE_BOXED).format(file=file)
        model = (self.model_name or "dory2-4b").split("/")[-1]
        asked = datetime.now(timezone.utc)
        async with httpx.AsyncClient(timeout=None) as client:
            r = await client.post(f"{self.api_base}/chat/completions", json={"model": model, "messages": [{"role": "user", "content": prompt}], **self.body})
        r.raise_for_status()
        reply = r.json()
        if "choices" not in reply:
            raise RuntimeError(f"no answer: {reply}")
        choice, usage = reply["choices"][0], reply["usage"]
        answer, reasoning = choice["message"].get("content") or "", choice["message"].get("reasoning_content") or ""
        saved = extract(answer, file)
        if file.startswith("/workspace/") and saved.strip():
            saved += "\n\n# The task's own tests, added by direct_agent.py\n" + tests(instruction)
        (self.logs_dir / ("saved" + Path(file).suffix)).write_text(saved)

        context.n_input_tokens, context.n_output_tokens = usage["prompt_tokens"], usage["completion_tokens"]
        context.metadata = {"finish_reason": choice["finish_reason"], "file": file, "saved": bool(saved.strip())}
        done = datetime.now(timezone.utc)
        metrics = {"prompt_tokens": usage["prompt_tokens"], "completion_tokens": usage["completion_tokens"]}
        trajectory = Trajectory(
            session_id=self.session_id or "direct",
            agent=Agent(name=self.name(), version=self.version(), model_name=model, extra={**self.body, "api_base": self.api_base}),
            steps=[
                Step(step_id=1, timestamp=asked.isoformat(), source="user", message=prompt),
                Step(step_id=2, timestamp=done.isoformat(), source="agent", model_name=model, message=answer, reasoning_content=reasoning or None,
                     metrics=Metrics(**metrics, extra={"finish_reason": choice["finish_reason"], "usage": usage})),
            ],
            final_metrics=FinalMetrics(total_prompt_tokens=usage["prompt_tokens"], total_completion_tokens=usage["completion_tokens"], total_steps=2),
        )
        (self.logs_dir / "trajectory.json").write_text(trajectory.model_dump_json(exclude_none=True, indent=1))

        if saved.strip():
            with tempfile.TemporaryDirectory() as folder:
                local = Path(folder) / "saved"
                local.write_text(saved)
                await environment.exec(f"mkdir -p {shlex.quote(str(Path(file).parent))}")
                await environment.upload_file(local, file)
