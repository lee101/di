# di live evals

Model: DeepSeek-V4.1-Flash (`deepseek-flash`) over the DeepSeek OpenAI-compatible API as a custom connection (OpenRouter blocks `deepseek/deepseek-v4-flash` for this account by guardrail; crouton alpha is retired). Binary: `zig-out/bin/di` v0.0.16, ReleaseFast, Zig 0.17. Harness: `benchmarks/di_evals.py`; raw rows in `docs/evals.json`. 3 repetitions each, medians, all runs `--full-access` in a scratch workspace.

## Token efficiency

| task | success | input tok | output tok | tool calls | wall s |
|---|---|---|---|---|---|
| trivial reply | 3/3 | 4873 | 2 | 0 | 1.5 |
| bash list | 3/3 | 9916 | 78 | 1 | 2.7 |
| grep count | 3/3 | 9926 | 64 | 1 | 3.1 |
| write file and run | 3/3 | 14974 | 102 | 2 | 4.1 |

The 4.9k-token floor is the system prompt and tool schemas; each extra step re-sends the prefix (input tokens are cumulative across steps).

## Bash tool latency, zash on and off

Six fixed pipelines, one bash call each, 3 runs per mode, `duration_ms` as reported by the shell tool (`FX_ZASH=0` vs default).

| mode | median ms | ls\|head | grep\|head | sort\|uniq | wc | find | for\|tr |
|---|---|---|---|---|---|---|---|
| bash | 14 | 12 | 14 | 16 | 13 | 16 | 14 |
| zash | 3 | 2 | 4 | 3 | 3 | 3 | 6 |

About 4.7x lower tool latency. End-to-end turn wall time is dominated by the model (median 9.3 s bash vs 8.3 s zash for six calls). Commands zash cannot parse, background jobs, non-bash snapshot shells and commands naming a profile alias or function run in real bash.

## Subagent fan-out

Prompt asks for N parallel `subagent` calls, each sleeping 4 s. Success requires every `agent-k` in the final output.

| N | success | wall s (per run) | input tok | output tok |
|---|---|---|---|---|
| 1 | 3/3 | 16, 40, 12 | 6.4k, 6.9k, 6.2k | 3 |
| 2 | 1/3 | 6, 6, 22 | 17k, 17k, 7k | 572, 565, 29 |
| 4 | 2/3 | 70, 85, 9 | 11k, 10k, 17k | 46, 133, 1203 |
| 8 | 0/3 | 12, 66, 11 | 18k, 8k, 18k | 2477, 69, 2159 |

Failures are model behavior, not transport: the model often claims the tool has no `run` action, falls back to `message` and polls children, or ends without a final text. Parallel calls are issued and children run concurrently when it works (N=4 finishing in 9 to 22 s against 16 s of serial sleep), but this is not a clean concurrency benchmark. Nested child tokens are not in `usage`.

## Live checks

- Tab queue (tmux, v0.0.16): with a 25 s bash turn running, Tab queued two prompts shown as `⇥` rows above the composer; Up on the empty composer restored the newest into the editor; Ctrl+C cleared it (cancel); the remaining queued prompt ran after the turn and answered SECONDDONE.
- `di ask --auto-next-steps --auto-next-idea` (120 s, then SIGINT): after the requested change it kept running turns on its own, adding tests, a Makefile, README and pyproject.toml, with passing test runs between turns.
