# Benchmarks

How well Dory2.0-4B answers when dory2-metal runs it. [Harbor](https://github.com/harbor-framework/harbor) gives out the tasks, checks the answers in containers and records everything.
The setup and all answers, with the model's reasoning, are in [benchmarks/harbor](benchmarks/harbor). For speed, and for a comparison with the exact 16-bit model, see the [README](README.md#speed).

## Results

dory2-metal 0.1.9, 8-bit weights, 4 loops, one try per task:

| | Tasks | Right | Score | 95 % interval |
|---|---|---|---|---|
| [HumanEvalFix](#humanevalfix), Python | 164 | 144 | **87.8 %** | 81.9 to 92.0 % |

More benchmarks are being run and will be added here. The interval covers only the luck of having these tasks and not others like them.

## How they were run

- The model gets each task once, in one message, without tools and without a second try. So the scores are the model's, not those of an agent around it. A small Harbor agent, [direct_agent.py](benchmarks/harbor/direct_agent.py), sends the
  task's own instruction with a note about how to answer, and saves the answer as the file that the task asks for: the last code block for a program, the content of the last `\boxed{}` for a question with a short answer.
  An answer in another form counts as wrong.
- `dory serve` ran with its default settings, on a MacBook Pro with M3 Max. Reasoning was on, and the server ends it after 8,192 tokens. An answer could have 10,240 tokens, reasoning included.
- Temperature 1.0 and top-p 0.95, as NVIDIA recommends, and seed 0.
- Harbor 0.31.0. The [configurations](benchmarks/harbor/configs) name the exact version of each set of tasks.

## HumanEvalFix

164 short Python functions with one bug each, from [HumanEvalPack](https://huggingface.co/datasets/bigcode/humanevalpack). The model sees the function and its tests, and has to return the repaired file. It passes if all tests do.
[All answers](benchmarks/harbor/jobs/humanevalfix)

| | |
|---|---|
| Repaired | 144 of 164 |
| Tokens written per task (median), with reasoning | 2,826 |
| Time for all tasks | 2.6 hours |

- **Reasoning that does not come to an end is a bad sign.** In 17 tasks it reached the limit of 8,192 tokens, and only 7 of these were repaired, against 137 of the other 147. The model does not repeat itself word for word there; it keeps
  doubting: "Wait", "Hmm", "Actually" and the like come 49 times in such an answer (median), against 8 times in the others, which are also shorter.
- **In 8 of the 20 failures there was no code block to save.** Six of these answers were JSON or an invented tool call, and two ran out of tokens. The code in some of the six may be right. The task's instruction, which is
  written for agents and mentions a "finish" tool, may have led the model to such answers.
- **The tests are added to every answer.** Harbor's check only runs the returned file, so a file without tests would always pass, and the model often leaves them out. The agent therefore adds the task's own tests at the end.
  With them, all 164 functions fail before the repair, as they should.

## Run them yourself

With Docker running, and `dory serve` in another terminal:

```bash
uv tool install harbor==0.31.0
```

```bash
benchmarks/harbor/run.sh humanevalfix -l 5
```

`-l 5` takes only the first five tasks. The job goes to `benchmarks/harbor/jobs`, where the published one has to be moved away first. This shows the score:

```bash
python3 benchmarks/harbor/report.py humanevalfix
```
