# Benchmarks

How well Dory2.0-4B answers when dory2-metal runs it. [Harbor](https://github.com/harbor-framework/harbor) gives out the tasks, checks the answers in containers and records everything.
The setup and all answers, with the model's reasoning, are in [benchmarks/harbor](benchmarks/harbor). For speed, and for a comparison with the exact 16-bit model, see the [README](README.md#speed).

## Results

dory2-metal 0.1.9 to 0.2.1, 8-bit weights, 4 loops, one try per task:

| | [Reasoning limit](#reasoning-limit) | Tasks | Right | Score | 95 % interval |
|---|---|---|---|---|---|
| [HumanEvalFix](#humanevalfix), Python | 32,768 tokens | 164 | 152 | **92.7 %** | 87.6 to 95.8 % |
| | 8,192 tokens | 164 | 145 | **88.4 %** | 82.6 to 92.5 % |
| HumanEvalFix, [short reasoning](#short-reasoning) | 8,192 tokens | 164 | 154 | **93.9 %** | 89.1 to 96.7 % |
| [AIME](#aime), maths | 32,768 tokens | 60 | 55 | **91.7 %** | 81.9 to 96.4 % |
| | 8,192 tokens | 60 | 46 | **76.7 %** | 64.6 to 85.6 % |
| AIME, [short reasoning](#short-reasoning) | 8,192 tokens | 60 | 42 | **70.0 %** | 57.5 to 80.1 % |

The limit is the number of tokens after which the model has to stop reasoning and answer. 32,768 is the default now; up to version 0.2.1 it was 8,192.

GPQA Diamond and LiveCodeBench are set up, but have not been run yet. The interval covers only the luck of having these tasks and not others like them.

## How they were run

- The model gets each task once, in one message, without tools and without a second try. So the scores are the model's, not those of an agent around it. A small Harbor agent, [direct_agent.py](benchmarks/harbor/direct_agent.py), sends the
  task's own instruction with a note about how to answer, and saves the answer as the file that the task asks for: the last code block for a program, the content of the last `\boxed{}` for a question with a short answer.
  An answer in another form counts as wrong.
- `dory serve` ran on a MacBook Pro with M3 Max, with reasoning on. With the limit of 8,192 tokens an answer could have 10,240 tokens, reasoning included, and with 32,768 it could have 34,816.
- **With the higher limit, only the 41 tasks that had reached the lower one were run again.** In the other 183 the reasoning had ended before, and the same seed gives the same answer, so a higher limit changes nothing there.
  In all 41, the new run repeated the old one word for word up to the old limit. HumanEvalFix allows 10 minutes per task, which was raised to 50 for this run. python-1, which failed, and python-147, which was repaired,
  needed a little more than 10.
- For the results with short reasoning, each request also said `reasoning_effort: low`. All other settings were the same.
- Temperature 1.0 and top-p 0.95, as NVIDIA recommends, and seed 0.
- Harbor 0.31.0. The [configurations](benchmarks/harbor/configs) name the exact version of each set of tasks.

## HumanEvalFix

164 short Python functions with one bug each, from [HumanEvalPack](https://huggingface.co/datasets/bigcode/humanevalpack). The model sees the function and its tests, and has to return the repaired file. It passes if all tests do.
All answers: [limit of 8,192](benchmarks/harbor/jobs/humanevalfix), [the 17 tasks run again with 32,768](benchmarks/harbor/jobs/humanevalfix-test-32768)

With the limit of 32,768 tokens:

| | |
|---|---|
| Repaired | 152 of 164 |
| Tokens written per task (median), with reasoning | 2,826 |
| Time for all tasks | 3.5 hours |

- **In 5 of the 12 failures there was no code block to save.** These answers were JSON or an invented tool call, and the code in some of them may be right. The task's instruction, which is
  written for agents and mentions a "finish" tool, may have led the model to such answers.
- **The tests are added to every answer.** Harbor's check only runs the returned file, so a file without tests would always pass, and the model often leaves them out. The agent therefore adds the task's own tests at the end.
  With them, all 164 functions fail before the repair and pass with the benchmark's own repair, as they should.
- **A correction:** until 31 December 2026 the agent took the wrong lines for the tests of python-119, so that task failed whatever the model answered. The model's repair was right. This page therefore said 144 and 153 of 164,
  where it now says 145 and 154.

## AIME

The 60 problems of the American Invitational Mathematics Examination of 2024 and 2025. Each answer is a whole number below 1,000.
All answers: [limit of 8,192](benchmarks/harbor/jobs/aime), [the 24 problems run again with 32,768](benchmarks/harbor/jobs/aime-test-32768). The problems themselves are left out, because the Mathematical Association of America
holds their copyright. Where the reasoning repeats ten or more words of a problem, `[…]` stands instead. Harbor's dataset has the problems under the same names.

With the limit of 32,768 tokens:

| | |
|---|---|
| Right | 55 of 60: 27 of 30 from 2024, 28 of 30 from 2025 |
| Tokens written per problem (median), with reasoning | 7,084 |

## Reasoning limit

Now and then the model goes on reasoning for very long, so dory2-metal makes it answer at some point. These are the same tasks with a limit of 8,192 and of 32,768 tokens:

| | Right | Reasoning reached the limit | Tokens written for all tasks, with reasoning |
|---|---|---|---|
| HumanEvalFix, 8,192 | 145 of 164 | 17 | 584,528 |
| HumanEvalFix, 32,768 | 152 of 164 | 1 | 763,332 |
| AIME, 8,192 | 46 of 60 | 24 | 361,175 |
| AIME, 32,768 | 55 of 60 | 1 | 567,565 |

- **Reasoning that is cut off is a bad sign.** Where it reached the limit of 8,192 tokens, 19 of 41 answers were right, against 172 of the other 183. The model does not repeat itself word for word there; it keeps
  doubting: "Wait", "Hmm", "Actually" and the like come 49 times in such an answer of HumanEvalFix (median), against 8 times in the others, which are also shorter.
- **With more room, it nearly always comes to an end.** With the higher limit, the reasoning ended by itself in 39 of the 41 tasks, after 8,313 to 32,155 tokens, and 35 answers were right. 17 were gained and one was lost: python-1, where
  the reasoning was cut off again. Luck alone gives a split at least that uneven about 1 time in 26 for HumanEvalFix (8 to 1) and 1 time in 256 for AIME (9 to 0).
- **It takes longer.** The 17 tasks of HumanEvalFix took 99 minutes instead of 46, and the longest of them 10 minutes instead of 3. Where the reasoning ends within 8,192 tokens, nothing changes.
  `--think-limit 8192` brings the lower limit back, for `dory` and for `dory serve`.

## Short reasoning

NVIDIA's chat format can ask the model to keep its reasoning short. In dory2-metal that is `dory --brief`, `dory serve --brief`, or `reasoning_effort: low` in a request. These are the same tasks with and without it,
one try each, both with the limit of 8,192 tokens (all answers with short reasoning: [HumanEvalFix](benchmarks/harbor/jobs/humanevalfix-low), [AIME](benchmarks/harbor/jobs/aime-low)):

| | Right | Reasoning reached the limit | Tokens written for all tasks, with reasoning |
|---|---|---|---|
| HumanEvalFix, normal | 145 of 164 | 17 | 584,528 |
| HumanEvalFix, short | 154 of 164 | 1 | 303,609 |
| AIME, normal | 46 of 60 | 24 | 361,175 |
| AIME, short | 42 of 60 | 10 | 250,157 |

- **For repairing functions, short reasoning did better, and that is probably not luck.** It repaired 12 functions that normal reasoning did not, and missed 3 that normal reasoning did repair. Luck alone gives a split at least that uneven
  about 1 time in 28. The gain is in coming to an end and in keeping to the format: of the 12, four had reached the limit with normal reasoning, and five had come as JSON or an invented tool call instead of code.
  With the higher limit, normal reasoning is about as good, with 152 of 164, but writes 2.5 times as many tokens as short reasoning.
- **For hard maths, normal reasoning did better, but that may be luck.** Short reasoning solved 2 problems that normal reasoning did not, and missed 6 that normal reasoning did solve. Luck alone gives a split at least that uneven about
  3 times in 10, so it would take more runs to be sure. Where normal reasoning came to an end, the two were about equal, with 35 and 34 of 36 right. The difference lies in the 24 problems where it reached the limit: 11 against 8.
  With the higher limit, normal reasoning solves 55 of 60. Short reasoning, which reached the lower limit in 10 problems, has not been tried with it.
- **Normal reasoning is the default.** For work on code, `dory serve --brief` is worth a try.

## Run them yourself

With Docker running, and `dory serve --think-limit 8192` in another terminal:

```bash
uv tool install harbor==0.31.0
```

```bash
benchmarks/harbor/run.sh humanevalfix -l 5
```

`-l 5` takes only the first five tasks. `aime`, `humanevalfix-low` and `aime-low` run the same way. `humanevalfix-test-32768` and `aime-test-32768` hold the tasks that were run again,
for a server with the default limit. The job goes to `benchmarks/harbor/jobs`, where the published one has to be moved away first. This shows the score:

```bash
python3 benchmarks/harbor/report.py humanevalfix
```
