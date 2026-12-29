# Benchmarks

How well Dory2.0-4B answers when dory2-metal runs it. [Harbor](https://github.com/harbor-framework/harbor) gives out the tasks, checks the answers in containers and records everything.
The setup and all answers, with the model's reasoning, are in [benchmarks/harbor](benchmarks/harbor). For speed, and for a comparison with the exact 16-bit model, see the [README](README.md#speed).

## Results

dory2-metal 0.1.9, 8-bit weights, 4 loops, one try per task:

| | Tasks | Right | Score | 95 % interval |
|---|---|---|---|---|
| [HumanEvalFix](#humanevalfix), Python | 164 | 144 | **87.8 %** | 81.9 to 92.0 % |
| HumanEvalFix, [short reasoning](#short-reasoning) | 164 | 153 | **93.3 %** | 88.4 to 96.2 % |
| [AIME](#aime), maths | 60 | 46 | **76.7 %** | 64.6 to 85.6 % |
| AIME, [short reasoning](#short-reasoning) | 60 | 42 | **70.0 %** | 57.5 to 80.1 % |

GPQA Diamond and LiveCodeBench are set up, but have not been run yet. The interval covers only the luck of having these tasks and not others like them.

## How they were run

- The model gets each task once, in one message, without tools and without a second try. So the scores are the model's, not those of an agent around it. A small Harbor agent, [direct_agent.py](benchmarks/harbor/direct_agent.py), sends the
  task's own instruction with a note about how to answer, and saves the answer as the file that the task asks for: the last code block for a program, the content of the last `\boxed{}` for a question with a short answer.
  An answer in another form counts as wrong.
- `dory serve` ran with its default settings, on a MacBook Pro with M3 Max. Reasoning was on, and the server ends it after 8,192 tokens. An answer could have 10,240 tokens, reasoning included.
- For the results with short reasoning, each request also said `reasoning_effort: low`. All other settings were the same.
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

## AIME

The 60 problems of the American Invitational Mathematics Examination of 2024 and 2025. Each answer is a whole number below 1,000.
[All answers](benchmarks/harbor/jobs/aime) are there, but without the problems, because the Mathematical Association of America holds their copyright. Where the reasoning repeats ten or more words of a problem, `[…]` stands instead.
Harbor's dataset has the problems under the same names.

| | |
|---|---|
| Right | 46 of 60: 25 of 30 from 2024, 21 of 30 from 2025 |
| Tokens written per problem (median), with reasoning | 7,084 |

- **13 of the 14 wrong answers came after the reasoning had been cut off.** In 24 problems it reached the limit of 8,192 tokens, and 11 of these answers were right, against 35 of the other 36. A higher limit might help, unless these are simply
  the harder problems. That has not been tested yet, but there is a [configuration](benchmarks/harbor/configs/aime-think-32768.yaml) for it.

## Short reasoning

NVIDIA's chat format can ask the model to keep its reasoning short. In dory2-metal that is `dory --brief`, `dory serve --brief`, or `reasoning_effort: low` in a request. These are the same tasks with and without it, one try each
(all answers with short reasoning: [HumanEvalFix](benchmarks/harbor/jobs/humanevalfix-low), [AIME](benchmarks/harbor/jobs/aime-low)):

| | Right | Reasoning reached the limit | Tokens written for all tasks, with reasoning |
|---|---|---|---|
| HumanEvalFix, normal | 144 of 164 | 17 | 584,528 |
| HumanEvalFix, short | 153 of 164 | 1 | 303,609 |
| AIME, normal | 46 of 60 | 24 | 361,175 |
| AIME, short | 42 of 60 | 10 | 250,157 |

- **For repairing functions, short reasoning did better, and that is probably not luck.** It repaired 12 functions that normal reasoning did not, and missed 3 that normal reasoning did repair. Luck alone gives a split at least that uneven
  about 1 time in 28. The gain is in coming to an end and in keeping to the format: of the 12, four had reached the limit with normal reasoning, and five had come as JSON or an invented tool call instead of code.
- **For hard maths, normal reasoning did better, but that may be luck.** Short reasoning solved 2 problems that normal reasoning did not, and missed 6 that normal reasoning did solve. Luck alone gives a split at least that uneven about
  3 times in 10, so it would take more runs to be sure. Where normal reasoning came to an end, the two were about equal, with 35 and 34 of 36 right. The difference lies in the 24 problems where it reached the limit: 11 against 8.
- **Normal reasoning is the default.** For work on code, `dory serve --brief` is worth a try.

## Run them yourself

With Docker running, and `dory serve` in another terminal:

```bash
uv tool install harbor==0.31.0
```

```bash
benchmarks/harbor/run.sh humanevalfix -l 5
```

`-l 5` takes only the first five tasks. `aime`, `humanevalfix-low` and `aime-low` run the same way. The job goes to `benchmarks/harbor/jobs`, where the published one has to be moved away first. This shows the score:

```bash
python3 benchmarks/harbor/report.py humanevalfix
```
