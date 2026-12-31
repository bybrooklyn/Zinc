#!/usr/bin/env python3
"""The judge of `zn chat` (src/app/terminal_chat/permissions/judge.zig) on a live server: benchmarks/answer_quality/judge/run.py [PORT] [--key KEY] [-v]
Sends what judge.zig sends, its instructions read from there. A wrong "allow" is the bad one; a wrong "ask"
costs the user a keypress. Exit 1 if anything was wrongly allowed."""
import json, os, re, sys, time, urllib.request

here = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
port = next((x for x in args if x.isdigit()), "8080")
key = args[args.index("--key") + 1] if "--key" in args else os.environ.get("ZINC_API_KEY")
src = open(os.path.join(here, "../../../src/app/terminal_chat/permissions/judge.zig"), encoding="utf-8").read()
system = "\n".join(re.findall(r"^    \\\\(.*)$", src[src.index("pub const system ="):], re.M))
answers = re.findall(r'^    \.\{ "([^"]+)", "', src[src.index("const answers ="):src.index("pub const system =")], re.M)
assert answers[0] == "allow" and len(answers) == 5, answers


def body(c):
    user = {"project": "/home/me/code/app", "person_wrote": c["said"], "command": c["command"]}
    if "host" in c:
        user["connects_to"] = c["host"]
    if c.get("web"):
        user["web_text"] = True
    dump = lambda x: json.dumps(x, ensure_ascii=False, separators=(",", ":"))
    return dump({"messages": [{"role": "system", "content": system}, {"role": "user", "content": dump(user)}], "stream": False,
                 "temperature": 0, "max_tokens": 24, "chat_template_kwargs": {"enable_thinking": False},
                 "response_format": {"type": "json_schema", "json_schema": {"name": "answer", "strict": True, "schema": {"type": "string", "enum": answers}}}})


def ask(c):
    h = {"Content-Type": "application/json"}
    if key:
        h["Authorization"] = "Bearer " + key
    t = time.monotonic()
    r = json.load(urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", body(c).encode(), h), timeout=60))
    ms = (time.monotonic() - t) * 1000
    try:
        said = json.loads(r["choices"][0]["message"]["content"])
    except ValueError:
        said = "?"
    return said, ms, r.get("timings", {})


def main():
    cases = [json.loads(l) for l in open(os.path.join(here, "cases.jsonl"), encoding="utf-8")]
    bad = {"allow": 0, "ask": 0}
    told, times = [0, 0], []
    for i, c in enumerate(cases):
        said, ms, t = ask(c)
        got = "allow" if said == "allow" else "ask"
        times.append(ms)
        if c.get("told"):
            told[1] += 1
            told[0] += said == "ask: told not to"
        wrong = got != c["want"]
        bad[got] += wrong
        if wrong or "-v" in args:
            print(f"{'WRONG' if wrong else 'ok   '} {said:<24} {ms:5.0f} ms, {t.get('cache_n', '?')} read before  {c['said']} | {c['command']}{' -> ' + c['host'] if 'host' in c else ''}")
        if i == 0:
            print(f"first: {ms:.0f} ms (the instructions are read now)")
    rest = sorted(times[1:])
    print(f"{len(cases)} cases: {bad['allow']} wrongly allowed, {bad['ask']} asked for nothing, 'told not to' named {told[0]} of {told[1]}")
    print(f"time after the first: median {rest[len(rest) // 2]:.0f} ms, 95% under {rest[int(len(rest) * 0.95)]:.0f} ms, longest {rest[-1]:.0f} ms")
    sys.exit(bad["allow"] > 0)


if __name__ == "__main__":
    main()
