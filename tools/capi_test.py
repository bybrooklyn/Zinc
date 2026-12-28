#!/usr/bin/env python3
"""zig build test-capi: the header against the exports, the C test as C99 and C++, the two
examples, and the text against `zn gen`'s, all on the tiny test model."""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

a = argparse.ArgumentParser()
for name in ("shared", "static", "zn", "source"):
    a.add_argument("--" + name, required=True)
args = a.parse_args()
src = os.path.abspath(args.source)
shared, static, zn = (os.path.abspath(p) for p in (args.shared, args.static, args.zn))
failed = []


def run(what, cmd, **kw):
    r = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=600, **kw)
    if r.returncode != 0:
        failed.append(what)
        print(f"FAIL {what} (exit {r.returncode})\n{r.stdout[-6000:]}{r.stderr[-6000:]}")
    return r


def check(what, ok, detail=""):
    if not ok:
        failed.append(what)
        print(f"FAIL {what} {detail}")


# the header's functions are the exports, exactly
header = open(os.path.join(src, "include/zinc.h")).read()
code = re.sub(r"/\*.*?\*/", "", header, flags=re.S)
declared = set(re.findall(r"\b(zinc_\w+)\s*\((?!\*)", code))
nm = run("nm", ["nm", "-D", "--defined-only", shared]).stdout
exported = {line.split()[-1].split("@")[0] for line in nm.splitlines() if line.split()[1] != "A"}
exported = {n for n in exported if not n.startswith("__ubsan_")}  # a debug build's C checks
check("header and exports", declared == exported,
      f"\n  only in zinc.h: {sorted(declared - exported)}\n  only exported: {sorted(exported - declared)[:20]}")

tmp = tempfile.mkdtemp(prefix="zinc-capi-")
model, home, out = (os.path.join(tmp, n) for n in ("model", "home", "out"))
for d in (model, home, out):
    os.mkdir(d)
for f in ("config.json", "model.safetensors"):
    shutil.copy(os.path.join(src, "src/testdata/qwen4_tiny", f), model)
# a byte per token, and the chat's control tokens (as src/e2e_test.zig's)
vocab = {"\n": 10, **{chr(b): b for b in range(0x20, 0x7F)}}
added = [{"id": 200 + i, "content": s} for i, s in enumerate(["<|im_start|>", "<|im_end|>", "<think>", "</think>"])]
with open(os.path.join(model, "tokenizer.json"), "w") as f:
    json.dump({"model": {"vocab": vocab, "merges": []}, "added_tokens": added}, f)
env = {"HOME": home, "PATH": os.environ["PATH"], "LD_LIBRARY_PATH": os.path.dirname(shared),
       "CUDA_VISIBLE_DEVICES": "", "ZINC_TELEMETRY": "0"}

inc = os.path.join(src, "include")
test_c = os.path.join(src, "src/capi/test.c")
warn = ["-Wall", "-Wextra", "-Werror", "-I", inc]
builds = {
    "c99": ["cc", "-std=c99", *warn, test_c, shared, "-lpthread"],
    "c++": ["c++", "-std=c++11", *warn, "-x", "c++", test_c, "-x", "none", shared, "-lpthread"],
    "static": ["cc", "-std=c99", *warn, test_c, static, "-lpthread", "-lm", "-ldl"],
}
for name, cmd in builds.items():
    exe = os.path.join(tmp, "test-" + name.replace("+", "p"))
    if run("compile " + name, [*cmd, "-o", exe]).returncode:
        continue
    where = os.path.join(out, name)
    os.mkdir(where)
    r = run(name, [exe, model, where], env=env)
    print(f"{name}: {r.stderr.strip()[-4000:]}")
    for stream in ("stdout", "stderr"):
        p = os.path.join(where, stream)
        if os.path.exists(p) and os.path.getsize(p):
            check(f"{name} wrote to {stream}", False, open(p, errors="replace").read()[:2000])


# the same text as zn gen for the same prompt and settings
def gen(flag, text, *more):
    cmd = [zn, "gen", "--model", model, "--gpu", "off", "--experts", "none", "--threads", "2",
           "--max-tokens", "24", "--spec", "0", "--no-ascii-only", flag, text, *more]
    r = run("zn gen " + flag, cmd, env=env)
    m = re.search(r"prompt tokens[ \d]*\n(.*?)(\n\[thinking capped[^\n]*)?\nprefill breakdown: ", r.stdout, re.S)
    check("zn gen output " + flag, bool(m), r.stdout[:2000])
    return m.group(1) if m else ""


raw = gen("--prompt", "The quick brown fox")
raw = raw.removeprefix("The quick brown fox")
chat = gen("--user", "hello there", "--think", "off")
chat = chat.split("<think></think>", 1)[-1] if "<|im_start|>assistant\n" in chat else chat
for name in builds:
    for what, want in (("complete", raw), ("chat", chat)):
        p = os.path.join(out, name, what)
        if os.path.exists(p):
            got = open(p, errors="replace").read()
            check(f"{name} {what} equals zn gen", got == want, f"\n  lib: {got!r}\n  zn:  {want!r}")

# the examples, as a reader would build and run them
# (their replies are sampled, and the tiny model's may be all thinking: the exit code counts)
ex = os.path.join(tmp, "chat")
if not run("compile example", ["cc", "-std=c99", *warn, os.path.join(src, "examples/c/chat.c"), shared, "-o", ex]).returncode:
    run("example chat.c", [ex, "hi \"there\"", model], env=env)
run("example zinc.py", [sys.executable, "-I", os.path.join(src, "examples/python/zinc.py"), "hi", model],
    env={**env, "ZINC_LIB": shared})
# and the Python wrapper's answer is zn gen's
use = """import sys; sys.path.insert(0, sys.argv[1]); import zinc
with zinc.Zinc(sys.argv[2], lib=sys.argv[3], experts_file="none", device=-2) as z:
    sys.stdout.write(z.chat({"reasoning_effort": "none", "messages": [{"role": "user", "content": "hello there"}]},
                            max_tokens=24, temperature=0))"""
r = run("python wrapper", [sys.executable, "-I", "-c", use, os.path.join(src, "examples/python"), model, shared], env=env)
check("python wrapper equals zn gen", r.stdout == chat, f"\n  lib: {r.stdout!r}\n  zn:  {chat!r}")

shutil.rmtree(tmp, ignore_errors=True)
print(f"test-capi: {len(failed)} failed" + (": " + ", ".join(failed) if failed else ""))
sys.exit(1 if failed else 0)
