#!/usr/bin/env python3
"""Paired speed test of two `zn` binaries: old and new take turns, one `zn gen` run each.
Measure: ms a round, corrected for tokens a round (ln ms = c + beta * ln tokens_a_round, beta fixed).
Prints the mean difference with its 95% interval. Stops when the interval is narrow enough or time is up.
usage: perf_ab.py --old BIN --new BIN --model DIR --experts FILE --dflash DIR [--spec 7] [--tokens 700]
       [--prompt TEXT] [--target 1.0] [--max-pairs 10] [--minutes 6] [--beta 0.449]
       [--wrap 'runlocked.sh 20 gpu,build'] [--env K=V ...]
Each run's output lines used: 'generated N tok in Ts (X tok/s)', 'N tokens a round',
'(ms a round, R rounds...): wall W'."""
import argparse, math, os, re, shlex, subprocess, sys, time

T_CRIT = {1: 12.71, 2: 4.30, 3: 3.18, 4: 2.78, 5: 2.57, 6: 2.45, 7: 2.36, 8: 2.31, 9: 2.26}
DEFAULT_PROMPT = ("Write a Python class for an LRU cache with get, put, delete and a size limit in bytes. "
                  "Add type hints and a short usage example.")


def parse(text):
    tps = re.search(r"generated \d+ tok in [\d.]+s \(([\d.]+) tok/s\)", text)
    tpr = re.search(r"([\d.]+) tokens a round", text)
    ms = re.search(r"\(ms a round, \d+ rounds[^)]*\): wall ([\d.]+)", text)
    if not (tps and tpr and ms):
        return None
    return {"tps": float(tps[1]), "tpr": float(tpr[1]), "ms": float(ms[1])}


def run_once(a, binary, out_dir, tag):
    cmd = shlex.split(a.wrap) + [
        "env", *a.env, binary, "gen", "--model", a.model, "--experts", a.experts, "--dflash", a.dflash,
        "--spec", str(a.spec), "--max-tokens", str(a.tokens), "--user", a.prompt]
    t0 = time.monotonic()
    r = subprocess.run(cmd, capture_output=True, text=True)
    el = time.monotonic() - t0
    with open(os.path.join(out_dir, tag + ".out"), "w") as f:
        f.write(r.stdout)
    with open(os.path.join(out_dir, tag + ".err"), "w") as f:
        f.write(r.stderr)
    p = parse(r.stdout + r.stderr)
    if r.returncode != 0 or p is None:
        sys.exit(f"run {tag} failed (rc {r.returncode}); see {out_dir}/{tag}.err")
    return p, el


def interval(d):
    n = len(d)
    m = sum(d) / n
    s = math.sqrt(sum((x - m) ** 2 for x in d) / (n - 1))
    half = T_CRIT.get(n - 1, 2.0) * s / math.sqrt(n)
    return m, half


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--old", required=True)
    p.add_argument("--new", required=True)
    p.add_argument("--model", required=True)
    p.add_argument("--experts", required=True)
    p.add_argument("--dflash", required=True)
    p.add_argument("--spec", type=int, default=7)
    p.add_argument("--tokens", type=int, default=700)
    p.add_argument("--prompt", default=DEFAULT_PROMPT)
    p.add_argument("--target", type=float, default=1.0, help="stop when the 95%% half-width is at most this many %%")
    p.add_argument("--max-pairs", type=int, default=10)
    p.add_argument("--minutes", type=float, default=6.0)
    p.add_argument("--beta", type=float, default=0.449)
    p.add_argument("--wrap", default="")
    p.add_argument("--env", nargs="*", default=[])
    p.add_argument("--out", required=True, help="folder for the run outputs")
    a = p.parse_args()
    os.makedirs(a.out, exist_ok=True)
    budget = a.minutes * 60
    start = time.monotonic()
    diffs = []
    last = 0.0
    for i in range(1, a.max_pairs + 1):
        if time.monotonic() - start + 2 * last > budget:
            print(f"time limit {a.minutes:g} min reached after {i - 1} pairs")
            break
        x, t1 = run_once(a, a.old, a.out, f"p{i}-old")
        y, t2 = run_once(a, a.new, a.out, f"p{i}-new")
        last = max(t1, t2)
        d = math.log(y["ms"] / x["ms"]) - a.beta * math.log(y["tpr"] / x["tpr"])
        diffs.append(d)
        m, half = interval(diffs) if len(diffs) > 1 else (d, float("nan"))
        print(f"pair {i}: old {x['ms']:.2f} ms/round {x['tpr']:.2f} tok/round, new {y['ms']:.2f} ms/round "
              f"{y['tpr']:.2f} tok/round, adjusted diff {100 * (math.exp(d) - 1):+.2f}%", flush=True)
        if len(diffs) >= 3 and 100 * (math.exp(half) - 1) <= a.target:
            print(f"stop: half-width within {a.target:g}%")
            break
    if len(diffs) < 2:
        sys.exit("fewer than 2 pairs: no interval")
    m, half = interval(diffs)
    lo, hi = 100 * (math.exp(m - half) - 1), 100 * (math.exp(m + half) - 1)
    print(f"new vs old, ms a round at equal tokens a round: {100 * (math.exp(m) - 1):+.2f}% "
          f"(95% CI {lo:+.2f}% to {hi:+.2f}%, n={len(diffs)} pairs, beta={a.beta})")


if __name__ == "__main__":
    main()
