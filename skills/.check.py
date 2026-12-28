"""Blocks by their fence: zig, zig build (a build.zig), rust, ts, ts test, go, go test, python, swift,
json (parsed). Any other fence fails. A file .wrong/<skill>/<name>: its first line is
`<comment> expect: <text of the error>`."""
import json, os, re, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.abspath(__file__))
TSC_DIR = os.environ.get("TSC_DIR", "")
SWIFTC = os.environ.get("SWIFTC") or shutil.which("swiftc")
TSCONFIG = {"compilerOptions": {"lib": ["ESNext"], "target": "ESNext", "module": "Preserve", "moduleDetection": "force",
    "moduleResolution": "bundler", "allowImportingTsExtensions": True, "verbatimModuleSyntax": True, "noEmit": True,
    "strict": True, "noUncheckedIndexedAccess": True, "types": ["bun"], "skipLibCheck": True}}
EXT = {"zig": "zig", "rust": "rs", "ts": "ts", "go": "go", "python": "py", "swift": "swift"}


def put(d, name, text):
    path = os.path.join(d, name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def run(d, *cmd):
    p = subprocess.run(cmd, cwd=d, capture_output=True, text=True, timeout=600)
    return p.returncode, p.stdout + p.stderr


def steps(d, *cmds):
    for c in cmds:
        rc, out = run(d, *c)
        if rc:
            return rc, out
    return 0, ""


def build(lang, kind, code, d):
    """(return code, output), or None when the tool is missing."""
    if lang == "zig" and kind == "build":
        put(d, "build.zig", code)
        put(d, "src/main.zig", "pub fn main() void {}\n")
        put(d, "src/root.zig", "")
        return steps(d, ["zig", "build", "-j2"])
    if lang == "zig":
        put(d, "s.zig", code)
        return steps(d, ["zig", "run" if "pub fn main" in code else "test", "s.zig"])
    if lang == "rust":
        put(d, "s.rs", code)
        test = [] if re.search(r"^(async )?fn main", code, re.M) else ["--test"]
        return steps(d, ["rustc", "--edition", "2024", *test, "-o", "s", "s.rs"], ["./s"])
    if lang == "go":
        name = "s_test.go" if kind == "test" else "s.go"
        put(d, name, code)
        put(d, "go.mod", "module s\n\ngo 1.27\n")
        return steps(d, ["go", "vet", "./..."], ["go", "test", "./..."] if kind == "test" else ["go", "run", "."])
    if lang == "ts":
        if not TSC_DIR:
            return None
        name = "s.test.ts" if kind == "test" else "s.ts"
        put(d, name, code)
        put(d, "tsconfig.json", json.dumps(TSCONFIG))
        os.symlink(os.path.join(TSC_DIR, "node_modules"), os.path.join(d, "node_modules"))
        return steps(d, ["node_modules/.bin/tsc"], ["bun", "test", "./" + name] if kind == "test" else ["bun", name])
    if lang == "python":
        put(d, "s.py", code)
        return steps(d, ["python3", "-W", "error::SyntaxWarning", "s.py"])
    if lang == "swift":
        if not SWIFTC:
            return None
        put(d, "s.swift", code)
        return steps(d, [SWIFTC, "-swift-version", "6", "-j2", "-o", "s", "s.swift"], ["./s"])
    if lang == "json":
        json.loads(code)
        return 0, ""
    return 1, "unknown fence: " + lang


def main():
    names = sys.argv[1:] or sorted(n for n in os.listdir(ROOT) if not n.startswith(".") and os.path.isdir(os.path.join(ROOT, n)))
    good = bad = skipped = 0

    def note(label, ok, out):
        nonlocal good, bad
        if ok:
            good += 1
        else:
            bad += 1
            print(f"FAIL {label}\n{out[:1500]}")

    for n in names:
        d = os.path.join(ROOT, n)
        for f in sorted(x for x in os.listdir(d) if x.endswith(".md")):
            text = open(os.path.join(d, f)).read()
            for m in re.finditer(r"^```([^\n]*)\n(.*?)^```$", text, re.M | re.S):
                lang, _, kind = m.group(1).strip().partition(" ")
                label = f"{n}/{f}:{text[:m.start()].count(chr(10)) + 1}"
                with tempfile.TemporaryDirectory() as tmp:
                    got = build(lang, kind, m.group(2), tmp)
                if got is None:
                    skipped += 1
                else:
                    note(label, got[0] == 0, got[1])
        w = os.path.join(ROOT, ".wrong", n)
        for f in sorted(os.listdir(w)) if os.path.isdir(w) else []:
            code = open(os.path.join(w, f)).read()
            want = code.split("\n", 1)[0].split("expect:", 1)[1].strip()
            lang = {v: k for k, v in EXT.items()}[f.rsplit(".", 1)[1]]
            with tempfile.TemporaryDirectory() as tmp:
                got = build(lang, "", code, tmp)
            if got is None:
                skipped += 1
            else:
                note(f".wrong/{n}/{f} (wanted: {want})", got[0] != 0 and want in got[1], got[1])
    print(f"{good} passed, {bad} failed, {skipped} not run (tool missing)")
    sys.exit(1 if bad else 0)


main()
