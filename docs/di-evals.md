# di live evals

Model: DeepSeek-V4.1-Flash (`deepseek-flash`) on the DeepSeek OpenAI-compatible API, configured as a custom connection in an isolated `HOME`. OpenRouter blocks `deepseek/deepseek-v4-flash` for this account by guardrail, and crouton alpha is retired. Binary: `zig-out/bin/di` v0.0.16, ReleaseFast, Zig 0.17. Harness: `benchmarks/di_evals.py`; raw rows in `docs/evals.json`. Five repetitions each, medians, `--full-access`, scratch workspace.

Harness note: `monitoring/run_agent.py` resets `HOME` to the real home, which silently selects the user's own provider settings. The harness therefore runs `env HOME=... di`, and an earlier set of numbers taken without that was discarded.

## Token efficiency

| task | success | input tok | output tok | tool calls | wall s |
|---|---|---|---|---|---|
| trivial reply | 5/5 | 4531 | 3 | 0 | 1.4 |
| bash list | 5/5 | 9306 | 135 | 1 | 3.6 |
| grep count | 5/5 | 9326 | 212 | 1 | 4.4 |
| write file and run | 5/5 | 13988 | 133 | 2 | 4.9 |

The 4.5k-token floor is the system prompt and tool schemas; each extra step re-sends the prefix.

## Bash tool latency, zash on and off

Six fixed pipelines, one bash call each, 5 runs per mode, `duration_ms` as reported by the shell tool (`FX_ZASH=0` vs default).

| mode | median ms | ls\|head | grep\|head | sort\|uniq | wc | find | for\|tr |
|---|---|---|---|---|---|---|---|
| bash | 16 | 14 | 16 | 17 | 15 | 15 | 16 |
| zash | 8 | 6 | 8 | 10 | 6 | 8 | 7 |

About 2x lower tool latency in this run (an earlier, quieter run measured 14 ms vs 3 ms; absolute values move with host load). Turn wall time is dominated by the model (median 12.0 s vs 11.9 s for six calls). Commands zash cannot parse, background jobs, non-bash snapshot shells and commands naming a profile alias or function run in real bash.

## Subagent fan-out

N parallel `subagent` message calls, each child sleeping 4 s then echoing its name. Success needs every `agent-k` in the final answer. Child tokens are summed from the child sessions' recorded usage.

| N | success | median wall s | parent in/out tok | children in/out tok | tool calls |
|---|---|---|---|---|---|
| 1 | 5/5 | 10.5 | 22.0k / 222 | 9.8k / 75 | 3 |
| 2 | 5/5 | 11.9 | 28.7k / 388 | 19.6k / 142 | 5 |
| 4 | 5/5 | 13.1 | 36.7k / 580 | 39.3k / 340 | 8 |
| 8 | 5/5 | 14.5 | 33.7k / 925 | 78.7k / 819 | 11 |

Wall time stays near 10 to 15 s while the serial sleep time grows to 32 s at N=8, so children run concurrently. Parent tokens are largely cache reads of the same prefix.

### Why it used to fail

Before the fix, N=4 runs needed 14 to 15 subagent calls and ended with repeated "Duplicate report" turns (observed in saved sessions, not measured as a success rate; earlier success-rate numbers were taken with the wrong provider and are discarded). The cause was in `di ask`, not the model. The `wait` tool tells the model a report "follows this result", but ask never opened steering or supplied a boundary callback, so a report posted during the turn could only run as a later turn. The model saw no report text, called `status` and `wait` repeatedly, re-messaged its children for a restatement, and finished with duplicate "Duplicate report from w1" chatter or no usable answer. Ask now opens the worker's steering for each turn and provides a `take_steering_boundary` callback, so reports join the running turn at the next boundary, as they already do in the interactive TUI. A test in `cli_ask.zig` covers it.

## Live checks

- Tab queue (tmux, v0.0.16): with a 25 s bash turn running, Tab queued two prompts shown as `⇥` rows above the composer; Up on the empty composer restored the newest into the editor; Ctrl+C cleared it; the remaining queued prompt ran after the turn.
- `di ask --auto-next-steps --auto-next-idea` (120 s, then SIGINT): after the requested change it kept running turns on its own, adding tests, a Makefile, README and pyproject.toml.
