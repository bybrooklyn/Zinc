#!/usr/bin/env python3
"""Moves the files of the old structure to the new folders (#110) and corrects every path to them.

    python3 dev_tools/engine_split/move.py --list   where each file goes, and the ones where.txt does not name
    python3 dev_tools/engine_split/move.py          moves them (git mv) and rewrites the paths

Run it from the repository's root, on a clean branch. It can run again after a merge: it moves what lies in an old folder
and leaves the rest. Files at their new places are found by where they came from (moved.txt, written here).
"""
import fnmatch, os, re, subprocess, sys

HERE = "dev_tools/engine_split"
if not os.path.exists(HERE + "/where.txt"):
    HERE = "tools/" + "engine_split"
# the folders beside src/: old -> new (the first that fits)
OUTER = {"assets/logo/": "logos/", "assets/": "logos/", "tools/": "dev_tools/", "scripts/": "dev_tools/", "calib/": "calibration_texts/",
         "ui/": "web_ui/", "evals/": "benchmarks/answer_quality/", "bench/": "benchmarks/coding_agents/"}
# the subfolders of dev_tools
TOOLS = {n: d for d, names in {
    "start": "start-gui.sh start-server.sh run-benchmark.sh run-tests.sh",
    "release": "install_test.sh release_test.sh release-verify.sh sign-release.sh sign_release_test.sh star_chart.py",
    "web_page": "get-ui.sh uipack.zig",
    "other_computers": "amd-check.ps1 amd-check.sh win-check-kit.sh win-check.ps1",
    "experiments": "bp3_lut_bench.c lqer_spectrum.py lsbdrop_error.py planesplit_model.py planesplit_traces.py ple_rowlat.c split_bench.cu twolink_bench.cu xcode_entropy.c xq_bench.c",
    "load_tests": "loadgen.py serve_soak.py lite_bench.sh xtier16_bench.sh needle.py perf_ab.py vram_frag.zig vram_hold.zig",
    "make_experts": "alloc.sh recal.sh",
    "generated_code": "gen_mv_spec.zig gen_widths.py ptx_pin.sh",
    "chat_demo": "chat-demo.py test_chat_demo.py",
}.items() for n in names.split()}
NEW = ("agent_tools", "app", "engine", "model_files", "operating_systems", "server", "tests", "third_party")
CODE = (".zig", ".c", ".h", ".cu", ".cuh", ".cpp", ".comp", ".glsl", ".metal", ".S", ".inc")


def git(*a):
    return subprocess.run(["git", *a], check=True, capture_output=True, text=True).stdout


def rules():
    out, folder = {}, None
    for l in open(f"{HERE}/where.txt", encoding="utf-8"):
        l = l.strip()
        if not l or l.startswith("#"):
            continue
        if l.startswith("["):
            folder = l[1:-1]
            out[folder] = []
        else:
            to, names = l.split(": ")
            out[folder].append((to, names.split()))
    return out


def fits(name, pat):
    if "." in pat:
        return fnmatch.fnmatchcase(name, pat)
    if "*" in pat:
        return fnmatch.fnmatchcase(name.split(".")[0], pat)
    return name in (pat + ".zig", pat + "_test.zig", pat + "_fuzz.zig")


def plan(files, old):
    """old path -> new path, for files that lie in an old folder"""
    r, out, lost = rules(), dict(old), []
    came = {}
    for a, b in old.items():
        came.setdefault(b, []).append(a)
    for f in files:
        if not f.startswith("src/") or f in out or f.endswith("/.gitkeep"):
            continue
        d, n = os.path.split(f[4:])
        for to, names in r.get(d, []):
            if any(fits(n, p) for p in names):
                out[f] = f"src/{to}/{n}"
                for a in came.get(f, []):
                    out[a] = out[f]
                break
        else:
            if d and not d.startswith("third_party") and not (d.split("/")[0] in NEW and d not in r):
                lost.append(f)
    for a in out:
        for _ in range(3):
            d, n = os.path.split(out[a][4:])
            to = next((to for to, names in r.get(d, []) if any(fits(n, p) for p in names)), None)
            if not to or to == d:
                break
            out[a] = f"src/{to}/{n}"
    return out, lost


def outer(p):
    for a, b in OUTER.items():
        if p.startswith(a):
            p = b + p[len(a):]
            name = p.removeprefix("dev_tools/")
            return f"dev_tools/{TOOLS[name]}/{name}" if name in TOOLS else p
    return None


def dotted(p):
    return p[4:].removesuffix(".zig").replace("/", ".")


def main():
    old = {}
    if os.path.exists(f"{HERE}/moved.txt"):
        old = dict(l.split() for l in open(f"{HERE}/moved.txt", encoding="utf-8"))
    files = git("ls-files").splitlines()
    have = set(files)
    m, lost = plan(files, old)
    twice = {}
    for a, b in m.items():
        twice.setdefault(b, []).append(a)
    bad = {b: a for b, a in twice.items() if len([x for x in a if x in have or x not in old]) > 1}
    if "--list" in sys.argv:
        for a, b in sorted(m.items(), key=lambda x: x[1]):
            print(b, "<-", a)
    for f in lost:
        print("no place for", f, file=sys.stderr)
    for b, a in bad.items():
        print("two files for one place:", b, a, file=sys.stderr)
    if lost or bad:
        sys.exit(1)
    if "--list" in sys.argv:
        return
    go = {a: b for a, b in m.items() if a in have and a != b}
    out = {f: outer(f) for f in files if outer(f)}
    go.update(out)
    # what lies in the folders beside src/, by its first name: only paths to something that is there are rewritten
    first = {a: set() for a in OUTER}
    for f in files:
        for a, b in OUTER.items():
            for d in (a, b):
                if f.startswith(d):
                    first[a].add(f[len(d):].split("/")[0])
    back = {}
    for a, b in [*m.items(), *out.items()]:
        if a != b:
            back.setdefault(b, []).append(a)
    known = set(m) | set(m.values()) | have
    for a, b in go.items():
        if b in have:
            sys.exit(f"{b} is there already, and so is {a}")
        os.makedirs(os.path.dirname(b), exist_ok=True)
        os.rename(a, b)

    # a file that has been moved before may still name an old path (merged work), so every file is read
    lit = re.compile(r'(@import|@embedFile|@cInclude)\("([^"\n]+)"\)|(#include\s+)"([^"\n]+)"')
    path = re.compile(r"(?<![\w.-])(src/)?((?:[a-z0-9_]+/)*[A-Za-z0-9_.-]+\.(?:zig|cuh|cu|ptx|comp|glsl|spv|metal|cpp|c|h|S|inc|json|txt|html|py|manifest))\b")
    mods = {dotted(a): dotted(b) for a, b in m.items() if a.endswith(".zig") and b.endswith(".zig")}
    fresh = set(mods.values())
    mod = re.compile(r"(?<![\w.])(?:" + "|".join(sorted({x.split(".")[0] for x in mods if "." in x})) + r")(?:\.[a-z0-9_]+)+")

    beside = re.compile(r"(?<![\w.~/$}-])((?:\.\.?/)*)(" + "|".join(a[:-1] for a in OUTER if a.count("/") == 1) + r")/([\w.*{$<-]+)")

    def side(x):
        if x[3][0] not in "{*$<" and x[3] not in first[x[2] + "/"] and not any(n.startswith(x[3].rstrip("*.")) for n in first[x[2] + "/"]):
            return x[0]
        return x[1] + outer(f"{x[2]}/{x[3]}/").removesuffix("/")

    def target(ref, at, now):
        """What `ref`, written in a file that lay at one of `at`, names: its new path"""
        for base in (*map(os.path.dirname, at), "src"):
            p = os.path.normpath(os.path.join(base, ref))
            if p in m:
                return m[p]
            if p in out:
                return out[p]
            if p in known:
                return p
        return None

    for f in files:
        now = go.get(f, f)
        if not os.path.isfile(now) or os.path.islink(now) or "/engine_split/" in now or now.endswith(("git/gitbox_test.zig", "shell/shell_mac_test.zig")):
            continue
        ext = os.path.splitext(now)[1]
        if ext in (".ptx", ".spv", ".jsonl", ".png", ".jpg", ".webp", ".f32", ".safetensors", ".pdf", ".zip", ".docx", ".csv", ".log"):
            continue
        if "testdata/" in now or now.startswith(("docs/reports/runs/", "docs/reports/handoff/", "benchmarks/coding_agents/tasks/", "calibration_texts/mix/c", "benchmarks/answer_quality/agent", "src/third_party/")):
            continue
        if ext == ".txt" and not now.endswith("by_title.txt"):
            continue
        try:
            text = open(now, encoding="utf-8", newline="").read()
        except UnicodeDecodeError:
            continue
        at = [f, now] if f in go else [now, *back.get(now, [])]
        new = text
        if ext in CODE and now.startswith("src/") or now in ("build.zig",) or now.startswith("dev_tools/"):

            def ref(x):
                word, r = (x[1], x[2]) if x[1] else (x[3], x[4])
                t = target(r, at, now)
                if t is None:
                    return x[0]
                from_src = all(os.path.normpath(os.path.join(os.path.dirname(x), r)) not in known for x in at)
                to = t[4:] if from_src and t.startswith("src/") else os.path.relpath(t, os.path.dirname(now) or ".")
                return f'{word}("{to}")' if x[1] else f'{word}"{to}"'

            new = lit.sub(ref, new)

        def word(x):
            p = "src/" + x[2]
            if p not in m or ("/" not in x[2] and not x[1]):
                return x[0]
            return (x[1] or "") + m[p][4:]

        # (what the line above wrote is relative to the new place, and no old path)
        parts = re.split(r'((?:@import|@embedFile|@cInclude)\("[^"\n]+"\)|#include\s+"[^"\n]+")', new)
        new = "".join(s if i % 2 else beside.sub(side, path.sub(word, s)) for i, s in enumerate(parts))
        if now.startswith(("dev_tools/test_runner/", "docs/")) or now in ("justfile",) or now.startswith(".github/"):

            def name(x):
                s = x[0].split(".")
                for n in range(len(s), 1, -1):
                    a = ".".join(s[:n])
                    if a in fresh:
                        break
                    if a in mods:
                        return ".".join([mods[a], *s[n:]])
                return x[0]

            new = mod.sub(name, new)
        if new != text:
            open(now, "w", encoding="utf-8", newline="").write(new)
    here = outer(HERE + "/").rstrip("/") if outer(HERE + "/") else HERE
    with open(f"{here}/moved.txt", "w", encoding="utf-8") as f:
        f.writelines(f"{a} {b}\n" for a, b in sorted(m.items()))
    for d, _, _ in sorted({x[0]: x for r in ("src", *(a.split("/")[0] for a in OUTER), *(b.split("/")[0] for b in OUTER.values())) for x in os.walk(r)}.values(), reverse=True):
        if not os.listdir(d):
            os.rmdir(d)
        elif os.path.exists(f"{d}/.gitkeep") and len(os.listdir(d)) > 1:
            os.remove(f"{d}/.gitkeep")
    print(len(go), "files moved")


main()
