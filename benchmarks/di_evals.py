#!/usr/bin/env python3
"""Live di evals against one model: token efficiency, bash latency (zash on/off), subagent fan-out.

usage: di_evals.py [--bin PATH] [--model ID] [--out PATH] [--reps N] [--fanout 1,2,4]
Writes machine-readable results; docs/di-evals.md is written from them by hand-checked review.
"""
import argparse, json, os, shutil, statistics, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUN_AGENT = os.path.join(os.path.dirname(ROOT), "monitoring", "run_agent.py")


def make_workspace():
    d = tempfile.mkdtemp(prefix="di-evals-")
    for i in range(6):
        with open(f"{d}/mod{i}.py", "w") as f:
            f.write("".join(f"# TODO item {i}.{j}\nx{j} = {j}\n" for j in range(i + 1)))
    with open(f"{d}/data.txt", "w") as f:
        f.write("".join(f"{w}\n" for w in ["a", "b", "a", "c", "b", "a"] * 20))
    return d


def ask(binary, model, prompt, cwd, env_extra=None, timeout=300, save=False):
    env = dict(os.environ, **(env_extra or {}))
    cmd = ["python3", RUN_AGENT, "env", f"HOME={os.environ['HOME']}", binary, "ask", *([] if save else ["--no-save"]), "--json", "--full-access", "--model", model, prompt]
    t0 = time.perf_counter()
    p = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)
    wall = time.perf_counter() - t0
    doc = None
    for line in reversed(p.stdout.splitlines()):
        if line.startswith("{"):
            try:
                doc = json.loads(line)
                break
            except ValueError:
                pass
    return doc or {"error": "no_json", "stderr": p.stderr[-300:]}, wall


def tokens(doc):
    u = doc.get("usage") or {}
    return u.get("input_tokens"), u.get("output_tokens")


def task_rows(binary, model, ws, reps):
    tasks = [
        ("trivial", "Reply with exactly: pong", lambda o: o.strip() == "pong"),
        ("bash_list", "Use the bash tool once to run `ls | head -3` and reply with only its output.", lambda o: "data.txt" in o and "mod0.py" in o),
        ("grep_count", "Use bash to count lines containing TODO across all *.py files (grep -h TODO *.py | wc -l). Reply with only the number.", lambda o: o.strip() == "21"),
        ("write_run", "Create sum.py that prints the sum of 1..10, run it with bash, and reply with only the printed number.", lambda o: o.strip() == "55"),
    ]
    rows = []
    for name, prompt, check in tasks:
        for rep in range(reps):
            doc, wall = ask(binary, model, prompt, ws)
            i, o = tokens(doc)
            rows.append({
                "task": name, "rep": rep, "success": bool(doc.get("exit_code") == 0 and check(doc.get("final_output", ""))),
                "input_tokens": i, "output_tokens": o, "steps": doc.get("steps"),
                "tool_calls": len(doc.get("tool_calls") or []), "wall_s": round(wall, 2), "error": doc.get("error"),
            })
            print(rows[-1], flush=True)
    return rows


BASH_CMDS = [
    "ls | head -3",
    "grep -rn TODO . | head -5",
    "cat data.txt | sort | uniq -c | sort -rn | head -3",
    "wc -l *.py",
    "find . -name '*.py' | head -4",
    "for i in 1 2 3; do echo $i; done | tr '\\n' ' '",
]


def bash_rows(binary, model, ws, reps):
    listing = "\n".join(f"{n+1}. {c}" for n, c in enumerate(BASH_CMDS))
    prompt = ("Run each of these commands with the bash tool, one separate bash call per command, in order, "
              "exactly as written, then reply with the word done:\n" + listing)
    rows = []
    for mode, flag in (("bash", "0"), ("zash", "1")):
        for rep in range(reps):
            doc, wall = ask(binary, model, prompt, ws, {"FX_ZASH": flag})
            calls = doc.get("tool_calls") or []
            i, o = tokens(doc)
            for c in calls:
                r = c.get("command_result") or {}
                rows.append({"mode": mode, "rep": rep, "command": r.get("command"), "duration_ms": r.get("duration_ms"), "exit_code": r.get("exit_code")})
            rows.append({"mode": mode, "rep": rep, "summary": True, "calls": len(calls), "input_tokens": i, "output_tokens": o, "wall_s": round(wall, 2)})
            print(rows[-1], flush=True)
    return rows


def session_usage(path):
    last = None
    try:
        for line in open(path):
            d = json.loads(line)
            if d.get("kind") == "set" and d.get("key") == "usage":
                last = d["value"]
    except OSError:
        pass
    return last or {}


def child_tokens(home, before, parent_id):
    root = os.path.join(home, ".fx", "sessions", "v2")
    total = {"input_tokens": 0, "output_tokens": 0, "children": 0}
    for name in set(os.listdir(root)) - before - {parent_id, "index.jsonl", "index.lock"}:
        u = session_usage(os.path.join(root, name, "log.jsonl"))
        if u:
            total["children"] += 1
            total["input_tokens"] += u.get("input_tokens") or 0
            total["output_tokens"] += u.get("output_tokens") or 0
    return total


def fanout_rows(binary, model, ws, ns, reps, env_extra=None):
    rows = []
    home = os.environ.get("HOME", "")
    root = os.path.join(home, ".fx", "sessions", "v2")
    for n, rep in ((n, r) for n in ns for r in range(reps)):
        per = "; ".join(f"agent w{k}: use bash to run sleep 4 then echo agent-{k}, and reply with only the echoed text" for k in range(1, n + 1))
        prompt = (f"Start {n} subagents in parallel with the subagent tool (action message), one call each, named w1 to w{n}. {per}. "
                  f"Then reply with the {n} echoed texts joined by commas.")
        before = set(os.listdir(root)) if os.path.isdir(root) else set()
        doc, wall = ask(binary, model, prompt, ws, env_extra, timeout=600, save=True)
        out = doc.get("final_output", "")
        i, o = tokens(doc)
        kids = child_tokens(home, before, doc.get("session_id", "")) if os.path.isdir(root) else {}
        rows.append({
            "subagents": n, "rep": rep, "wall_s": round(wall, 2), "input_tokens": i, "output_tokens": o,
            "child_input_tokens": kids.get("input_tokens"), "child_output_tokens": kids.get("output_tokens"),
            "child_sessions": kids.get("children"),
            "tool_calls": len(doc.get("tool_calls") or []),
            "success": doc.get("exit_code") == 0 and all(f"agent-{k}" in out for k in range(1, n + 1)),
            "final_output": out[:200], "error": doc.get("error"),
        })
        print(rows[-1], flush=True)
    return rows


def med(xs):
    xs = [x for x in xs if x is not None]
    return round(statistics.median(xs), 2) if xs else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=os.path.join(ROOT, "zig-out/bin/di"))
    ap.add_argument("--model", default="deepseek-flash")
    ap.add_argument("--out", default=os.path.join(ROOT, "docs/evals.json"))
    ap.add_argument("--reps", type=int, default=3)
    ap.add_argument("--fanout", default="1,2,4")
    ap.add_argument("--fanout-chat-url", default=None, help="loopback relay URL exported as FX_E2E_OPENPATHS_CHAT_URL for the fan-out runs")
    ap.add_argument("--only", default="tasks,bash,fanout")
    a = ap.parse_args()
    ws = make_workspace()
    try:
        only = a.only.split(",")
        tasks = task_rows(a.bin, a.model, ws, a.reps) if "tasks" in only else []
        bash = bash_rows(a.bin, a.model, ws, a.reps) if "bash" in only else []
        fan = fanout_rows(a.bin, a.model, ws, [int(x) for x in a.fanout.split(",")], a.reps,
                          {"FX_E2E_OPENPATHS_CHAT_URL": a.fanout_chat_url} if a.fanout_chat_url else None) if "fanout" in only else []
    finally:
        shutil.rmtree(ws, ignore_errors=True)
    per_cmd = {}
    for r in bash:
        if r.get("summary"):
            continue
        if r.get("command") is None:
            continue
        per_cmd.setdefault(r["command"], {"bash": [], "zash": []})[r["mode"]].append(r["duration_ms"])
    summary = {
        "bash_tool_ms_median": {m: med([r["duration_ms"] for r in bash if not r.get("summary") and r["mode"] == m]) for m in ("bash", "zash")},
        "per_command_ms_median": {c: {m: med(v[m]) for m in v} for c, v in per_cmd.items()},
    }
    doc = {"model": a.model, "binary": a.bin, "date": time.strftime("%Y-%m-%d"), "reps": a.reps,
           "tasks": tasks, "bash_latency": bash, "bash_summary": summary, "subagent_fanout": fan}
    with open(a.out, "w") as f:
        json.dump(doc, f, indent=1)
    print(json.dumps(summary, indent=1))


if __name__ == "__main__":
    sys.exit(main())
