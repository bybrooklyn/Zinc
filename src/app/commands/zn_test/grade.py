# Judges one reply inside the sandbox (grade.zig). argv[1]: {"key": ..., "reply": ...}. Prints {"r": "pass|fail|skip", "why": ...}.
import json, math, os, re, resource, subprocess, sys
from fractions import Fraction

W = "/tmp/w"
MARK = "===ZN==="


class Skip(Exception):
    pass


def lines(t):
    return [x.strip() for x in t.splitlines() if x.strip()]


# --- a number, a word, a pattern ---

def numbers(t):
    t = t.replace("\u2212", "-").replace("\\,", "").replace("{,}", "")
    t = re.sub(r"\\[dt]?frac\{(-?\d+)\}\{(\d+)\}", r"\1/\2", t)
    out = []
    for m in re.finditer(r"(?<![\w.])[-+]?(?:\d+/\d+|\d*\.\d+(?:[eE][-+]?\d+)?|\d+(?:[eE][-+]?\d+)?)", t):
        try:
            out.append(float(Fraction(m.group(0))) if "/" in m.group(0) else float(m.group(0)))
        except (ValueError, ZeroDivisionError):
            pass
    return out


def numeric(k, reply):
    want = k["expected_value"]
    want = [float(x) for x in (want if isinstance(want, list) else [want])]
    tol = float(k.get("tolerance", 0)) + 1e-9
    ls = lines(reply)
    # only where an answer stands: "final answer: ...", a box, the last line (or the one before, if it has no number)
    places = re.findall(r"final answer[^:\n]*:\s*(.+)$", reply, re.I | re.M)[-1:] + re.findall(r"\\boxed\{(.+)\}", reply)[-1:] + [next((x for x in ls[:-3:-1] if numbers(x)), "")]
    for p in places:
        for q in (re.sub(r"(?<=\d),(?=\d{3}(?!\d))", "", p), p):
            left = numbers(q)
            for w in want:
                hit = next((i for i, x in enumerate(left) if abs(x - w) <= tol), None)
                if hit is None:
                    break
                left.pop(hit)
            else:
                return True, ""
    return False, "wanted %s" % k["expected_value"]


def exact(k, reply):
    want = re.escape(k["expected_string"].strip().lower())
    ls = [re.sub(r"[*_`$]", "", x).lower() for x in lines(reply)]
    ok = any(re.search(r"(?<!\w)%s(?!\w)" % want, x) for x in ls[:1] + ls[-1:])
    return ok, "" if ok else "wanted %s" % k["expected_string"]


def sentinel(k, reply):
    ls = lines(reply)
    scope = k.get("sentinel_scope", "full_response")
    t = reply.strip() if scope == "full_response" else (ls or [""])[-1 if scope == "last_line" else 0]
    ok = bool(re.search(k["sentinel_pattern"], t, re.M | re.S))
    return ok, "" if ok else "not in the form asked for"


# --- code: run it, compare what it returns ---

def blocks(reply):
    """(line before, info string, body) of every fenced block."""
    out, before, cur = [], "", None
    for ln in reply.splitlines():
        s = ln.strip()
        if cur is None:
            if s.startswith("```") or s.startswith("~~~"):
                cur = (before, s[3:].strip(), [], s[:3])
            elif s:
                before = s
        elif s == cur[3]:
            out.append((cur[0], cur[1], "\n".join(cur[2]) + "\n"))
            cur, before = None, ""
        else:
            cur[2].append(ln)
    return out


def submission(k, reply):
    bs = blocks(reply)
    files = k.get("files") or []
    if len(files) > 1:
        got = {}
        for before, info, body in bs:
            head = before + " " + info + " " + (body.splitlines() or [""])[0]
            for f in files:
                if re.search(r"(?<![\w./-])%s(?!\w)" % re.escape(f), head):
                    got[f] = body
        missing = [f for f in files if f not in got]
        return (None, "no " + ", ".join(missing)) if missing else (got, "")
    if not bs:
        return None, "no code in the reply"
    tags = {"python": ("python", "py", "python3"), "rust": ("rust", "rs")}[k["language"]]
    mine = [b for b in bs if b[1].lower().split(" ")[0].split(",")[0] in tags]
    # the last one that has the function: broken code is often quoted before it, an example of its use comes after
    defines = r"^\s*(?:pub\s+)?(?:def|fn)\s+%s\b" % re.escape(k["entry_point"])
    whole = [b for b in mine or bs if re.search(defines, b[2], re.M)]
    return {"submission." + tags[1]: (whole or mine or bs)[-1][2]}, ""


def run(argv, seconds, mem, procs):
    def limits():
        resource.setrlimit(resource.RLIMIT_AS, (mem, mem))
        resource.setrlimit(resource.RLIMIT_CPU, (seconds, seconds))
        resource.setrlimit(resource.RLIMIT_NPROC, (procs, procs))
        resource.setrlimit(resource.RLIMIT_FSIZE, (64 << 20, 64 << 20))
    with open("/tmp/out", "wb") as o, open("/tmp/err", "wb") as e:
        try:
            rc = subprocess.run(argv, cwd=W, stdin=subprocess.DEVNULL, stdout=o, stderr=e, timeout=seconds, preexec_fn=limits).returncode
        except subprocess.TimeoutExpired:
            return None, "", "too slow"
    read = lambda p: open(p, "rb").read(1 << 20).decode("utf-8", "replace")
    return rc, read("/tmp/out"), read("/tmp/err")


def same(got, want):
    if isinstance(got, bool) or isinstance(want, bool):
        return got is want
    if isinstance(got, (int, float)) and isinstance(want, (int, float)):
        return got == want or math.isclose(got, want, rel_tol=1e-9, abs_tol=1e-9)
    if isinstance(got, list) and isinstance(want, list):
        return len(got) == len(want) and all(map(same, got, want))
    if isinstance(got, dict) and isinstance(want, dict):
        return got.keys() == want.keys() and all(same(got[x], want[x]) for x in want)
    return got == want


def split_top(s):
    out, depth, cur = [], 0, ""
    for c in s:
        depth += (c in "<([{") - (c in ">)]}")
        if c == "," and depth == 0:
            out.append(cur)
            cur = ""
        else:
            cur += c
    return out + [cur] if cur.strip() else out


def param_types(code, fn):
    m = re.search(r"\bfn\s+%s\s*(?:<[^(]*>)?\(" % re.escape(fn), code)
    if not m:
        return None
    depth, i = 1, m.end()
    while i < len(code) and depth:
        depth += (code[i] == "(") - (code[i] == ")")
        i += 1
    return [p.partition(":")[2].strip() for p in split_top(code[m.end():i - 1])]


def rust(v, t):
    """`v` as a Rust expression of type `t`."""
    m = re.match(r"&\s*(?:'\w+\s+)?(mut\s+)?", t)
    if m:
        inner = t[m.end():].strip()
        return json.dumps(v, ensure_ascii=False) if inner == "str" else "&" + (m.group(1) or "") + rust(v, inner)
    if t.startswith("Option<"):
        return "None" if v is None else "Some(%s)" % rust(v, t[7:-1].strip())
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, str):
        s = json.dumps(v, ensure_ascii=False)
        return s + ".to_string()" if t == "String" else "'%s'" % v if t == "char" else s
    if isinstance(v, (int, float)):
        return repr(float(v)) if t in ("f64", "f32") else repr(v)
    if isinstance(v, list):
        if t.startswith("("):
            return "(%s,)" % ", ".join(map(rust, v, map(str.strip, split_top(t[1:-1]))))
        if t.startswith("Vec<"):
            inner, vec = t[4:-1].strip(), "vec!"
        elif t.startswith("["):
            inner, vec = t[1:-1].partition(";")[0].strip(), ""
        else:
            raise Skip("cannot pass a list as " + t)
        return "%s[%s]" % (vec, ", ".join(rust(x, inner) for x in v))
    raise Skip("cannot pass %r as %s" % (v, t))


def from_debug(s):
    """What Rust's {:?} printed, as JSON would hold it."""
    s = s.strip()
    for x in (s, "[" + s[1:-1] + "]" if s[:1] == "(" else s, re.sub(r"\(([^()]*)\)", r"[\1]", s)):
        try:
            return json.loads(x)
        except ValueError:
            pass
    m = re.match(r"Some\((.*)\)$", s, re.S)
    return None if s == "None" else from_debug(m.group(1)) if m else s


def execution(k, reply):
    files, why = submission(k, reply)
    if files is None:
        return False, why
    fn, tests = k["entry_point"], k["hidden_tests"]
    root = (k.get("files") or list(files))[-1] if len(files) > 1 else next(iter(files))
    os.makedirs(W, exist_ok=True)
    if k["language"] == "rust":
        if not os.path.exists("/usr/bin/rustc"):
            raise Skip("no rustc here")
        code = re.sub(r"\bfn\s+main\s*\(", "fn submission_main(", files[root])
        types = param_types(code, fn)
        if types is None:
            return False, "no fn " + fn
        if any(len(types) != len(t["args"]) for t in tests):
            return False, "fn %s takes other arguments" % fn
        calls = "".join('    println!("%s{:?}", %s(%s));\n' % (MARK, fn, ", ".join(map(rust, t["args"], types))) for t in tests)
        # (the questions give files of a larger program: nothing in them says that they belong together)
        mods = [f[:-3] for f in files if f != root and not any(re.search(r"\bmod\s+%s\s*;" % re.escape(f[:-3]), b) for b in files.values())]
        files[root] = code + "".join("\nmod %s;" % m for m in mods) + "\nfn main() {\n" + calls + "}\n"
    else:
        files["zn_run.py"] = (
            "import json, sys\nsys.path.insert(0, %r)\nfrom %s import %s as f\n" % (W, root[:-3], fn)
            + "for a in json.loads(%r):\n    try:\n        r = json.dumps(f(*a))\n    except Exception as e:\n        r = '!' + repr(e)\n" % json.dumps([t["args"] for t in tests])
            + "    print('\\n%s' + r.replace('\\n', ' '))\n" % MARK
        )
    for name, body in files.items():
        with open(os.path.join(W, name), "w") as f:
            f.write(body)
    if k["language"] == "rust":
        rc, _, err = run(["/usr/bin/rustc", "--sysroot", "/usr", "--edition", "2021", "-Awarnings", root, "-o", "a.out"], 60, 4 << 30, 256)
        if rc != 0:
            e = [x for x in err.splitlines() if x.startswith("error")]
            return False, "does not compile: " + (e or [err[-200:]])[0]
        rc, out, err = run([W + "/a.out"], 10, 1 << 30, 32)
    else:
        rc, out, err = run(["/usr/bin/python3", "-s", "zn_run.py"], 10, 1 << 30, 32)
    got = [x[len(MARK):] for x in out.splitlines() if x.startswith(MARK)]
    good = 0
    for g, t in zip(got, tests):
        try:
            good += same(from_debug(g) if k["language"] == "rust" else json.loads(g), t["expected"])
        except ValueError:
            pass
    if good == len(tests):
        return True, ""
    last = (err.strip().splitlines() or [""])[-1] if rc != 0 else ""
    return False, "%d of %d tests%s" % (good, len(tests), ": " + last[:200] if last else "")


def main():
    x = json.loads(sys.argv[1])
    try:
        ok, why = {"numeric": numeric, "exact_string": exact, "sentinel": sentinel, "execution": execution}[x["key"]["grading_type"]](x["key"], x["reply"])
        r = "pass" if ok else "fail"
    except Skip as e:
        r, why = "skip", str(e)
    print(json.dumps({"r": r, "why": why}))


main()
