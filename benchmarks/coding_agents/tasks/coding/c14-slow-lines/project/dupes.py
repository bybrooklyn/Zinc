"""Find lines of a log that say nearly the same."""
import re


def normalize(line):
    line = re.sub(r"0x[0-9a-f]+", "<hex>", line.lower())
    line = re.sub(r"\d+", "<n>", line)
    return " ".join(line.split())


def group(lines):
    """Groups of line numbers whose lines normalize to the same text.

    Only groups of two or more, the largest first; equal sizes in the order of their first line.
    Blank lines are left out. Each group is (text, [line numbers in order]).
    """
    out = []
    for i in range(len(lines)):
        if normalize(lines[i]) == "":
            continue
        if any(normalize(lines[i]) == g[0] for g in out):
            continue
        same = [j for j in range(len(lines)) if normalize(lines[j]) == normalize(lines[i])]
        if len(same) > 1:
            out.append((normalize(lines[i]), same))
    out.sort(key=lambda g: (-len(g[1]), g[1][0]))
    return out


def window(lines, n):
    """For each line: how many of the n lines before it normalize to the same text."""
    res = []
    for i in range(len(lines)):
        res.append(sum(1 for j in range(max(0, i - n), i) if normalize(lines[j]) == normalize(lines[i])))
    return res


def nearest(lines):
    """For each line: how far away the nearest other line with the same normalized text is, or None."""
    res = []
    for i in range(len(lines)):
        far = [abs(i - j) for j in range(len(lines)) if j != i and normalize(lines[j]) == normalize(lines[i])]
        res.append(min(far) if far else None)
    return res
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
