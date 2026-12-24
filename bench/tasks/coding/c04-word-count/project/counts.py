import argparse
import sys


def count(text):
    return {"lines": text.count("\n"), "words": len(text.split()), "chars": len(text)}


def main(argv=None):
    p = argparse.ArgumentParser(prog="counts")
    p.add_argument("file", nargs="?", help="file to read (default: standard input)")
    p.add_argument("--lines", action="store_true", help="print only the number of lines")
    a = p.parse_args(argv)
    if a.file:
        with open(a.file, encoding="utf-8") as f:
            text = f.read()
    else:
        text = sys.stdin.read()
    c = count(text)
    if a.lines:
        print(c["lines"])
    else:
        print(c["lines"], c["words"], c["chars"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
