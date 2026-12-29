# Copyright 2026 Peter Marelas
# SPDX-License-Identifier: Apache-2.0
"""Sums up a Harbor job, checks it, and makes it fit to publish.

    python3 benchmarks/harbor/report.py humanevalfix              the score, and what looks wrong
    python3 benchmarks/harbor/report.py humanevalfix --publish    also takes local paths out of the files, AIME's problems, and GPQA's questions and answers
"""
import json
import math
import re
import statistics
import sys
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = str(HERE.parent.parent)
REACHED = {1, 10, 33, 80, 93, 108, 109, 119, 122, 127, 132, 140, 142, 145, 147, 154, 158}  # tasks whose reasoning reached the limit in jobs/humanevalfix
WITHHELD = "[withheld: GPQA's authors ask that its questions are not put online as plain text]"
LEFT_OUT = ("[left out: the problem, which is copyrighted by the Mathematical Association of America. The dataset has it under this task's name. "
            "In the model's answer, […] stands for passages that repeat it]")
ASKED = re.compile(r"(.*? 999 inclusive\.\s+)(.*?)(\s+---\nYou have no tools.*)", re.S)       # AIME's instruction, the problem, and the note of direct_agent.py
SECRET = re.compile(r"\b(sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_\w{20,}|hf_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16})\b|-----BEGIN [A-Z ]*PRIVATE KEY")


def wilson(k, n, z=1.96):
    """The 95 % interval of a share."""
    p, d = k / n, 1 + z * z / n
    m, w = (p + z * z / 2 / n) / d, z * math.sqrt(p * (1 - p) / n + z * z / 4 / n / n) / d
    return 100 * (m - w), 100 * (m + w)


def group(job, task):
    if job.startswith("aime"):
        return "AIME 2025" if re.search(r"/i{1,2}-\d+$", task) else "AIME 2024"
    if job.startswith("humanevalfix-test"):                 # see configs/humanevalfix-test-*.yaml
        return "reached the limit before" if int(task.split("-")[-1]) in REACHED else "random others"
    return "all"


def without(problem, text, n=10):
    """The text without passages of n or more words in a row that are also in the problem."""
    word = re.compile(r"[A-Za-z0-9]+")
    asked, found = [w.lower() for w in word.findall(problem)], list(word.finditer(text))
    known, repeated = {tuple(asked[i:i + n]) for i in range(len(asked) - n + 1)}, [False] * len(found)
    for i in range(len(found) - n + 1):
        if tuple(m[0].lower() for m in found[i:i + n]) in known:
            repeated[i:i + n] = [True] * n
    out, at = "", 0
    for i, m in enumerate(found):
        if repeated[i]:
            if i == 0 or not repeated[i - 1]:
                out += text[at:m.start()] + "[…]"
            at = m.end()
    return out + text[at:]


def main():
    job, publish = sys.argv[1], "--publish" in sys.argv
    folder, trials = HERE / "jobs" / job, []
    for d in sorted(p for p in folder.iterdir() if p.is_dir()):
        if not (d / "result.json").exists():
            print("unfinished:", d.name)
            continue
        r = json.loads((d / "result.json").read_text())
        a = r.get("agent_result") or {}
        meta, steps = a.get("metadata") or {}, []
        if (t := d / "agent/trajectory.json").exists():
            steps = json.loads(t.read_text())["steps"]
        usage = steps[1]["metrics"]["extra"]["usage"] if steps else {}
        seconds = None
        if e := r.get("agent_execution"):
            from datetime import datetime
            seconds = (datetime.fromisoformat(e["finished_at"]) - datetime.fromisoformat(e["started_at"])).total_seconds()
        trials.append({"name": d.name, "task": r["task_name"], "reward": ((r.get("verifier_result") or {}).get("rewards") or {}).get("reward"),
                       "error": (r.get("exception_info") or {}).get("exception_type"), "tokens": a.get("n_output_tokens"), "seconds": seconds,
                       "finish": meta.get("finish_reason"), "saved": meta.get("saved"),
                       "thought": (usage.get("completion_tokens_details") or {}).get("reasoning_tokens"),
                       "cut": bool(steps) and "I have thought about this for long enough" in (steps[1].get("reasoning_content") or "")[-200:]})

    groups = defaultdict(list)
    for t in trials:
        groups[group(job, t["task"])].append(t)
    if len(groups) > 1:
        groups["all"] = trials
    for g, ts in sorted(groups.items()):
        n, k = len(ts), sum(t["reward"] == 1 for t in ts)
        low, high = wilson(k, n)
        cut = [t for t in ts if t["cut"]]
        print(f"{job} {g}: {k} of {n} = {100 * k / n:.1f} % (95 % interval {low:.1f} to {high:.1f}); reasoning cut short in {len(cut)}, {sum(t['reward'] == 1 for t in cut)} of them right; "
              f"tokens median {statistics.median(t['tokens'] or 0 for t in ts):.0f}, sum {sum(t['tokens'] or 0 for t in ts)}; {sum(t['seconds'] or 0 for t in ts) / 3600:.2f} h")
    print("ends:", dict(Counter(t["finish"] for t in trials)), "| no file:", [t["name"] for t in trials if not t["saved"]], "| errors:", [(t["name"], t["error"]) for t in trials if t["error"]],
          "| no score:", [t["name"] for t in trials if t["reward"] is None])

    if job.startswith("humanevalfix"):                       # its check passes a file without tests, so make sure that they were there
        for t in trials:
            saved = folder / t["name"] / "agent/saved.py"
            if t["reward"] == 1 and not re.search(r"# The task's own tests.*\ndef check\(.*\n +assert .*\ncheck\(\w+\)\s*$", saved.read_text(), re.S):
                print("passed without tests:", t["name"])

    if publish:
        for f in sorted(p for p in folder.rglob("*") if p.is_file()):
            text = old = f.read_text()
            if job.startswith("aime") and f.name == "trajectory.json" and LEFT_OUT not in text:
                x = json.loads(text)
                question, *answers = x["steps"]
                if not (m := ASKED.fullmatch(question["message"])):
                    sys.exit(f"{f}: cannot tell the problem from the instruction")
                question["message"] = m[1] + LEFT_OUT + m[3]
                for s in answers:
                    for k in ("message", "reasoning_content"):
                        if s.get(k):
                            s[k] = without(m[2], s[k])
                text = json.dumps(x, indent=1, ensure_ascii=False)
            if job.startswith("gpqa"):
                if f.name == "trajectory.json":
                    x = json.loads(text)
                    for s in x["steps"]:
                        for k in ("message", "reasoning_content"):
                            if s.get(k):
                                s[k] = WITHHELD
                    text = json.dumps(x, indent=1)
                elif f.name == "saved.txt":
                    text = WITHHELD
                elif f.name == "test-stdout.txt":
                    text = re.sub(r"^(Expected|Got): .*$", r"\1: [withheld]", text, flags=re.M)
            text = text.replace(f"file://{REPO}/", "").replace(REPO + "/", "").replace(str(Path.home()), "~")
            if m := SECRET.search(text):
                sys.exit(f"{f} seems to contain a secret: {m[0][:8]}…")
            if text != old:
                f.write_text(text)
        files = [p for p in folder.rglob("*") if p.is_file()]
        print(f"ready to publish: {len(files)} files, {sum(p.stat().st_size for p in files) / 1e6:.1f} MB, largest {max(p.stat().st_size for p in files) / 1e6:.2f} MB")


main()
