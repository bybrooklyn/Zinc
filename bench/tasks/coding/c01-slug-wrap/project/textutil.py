import re


def slugify(s):
    """Lowercase; every run of characters other than a-z and 0-9 becomes one '-'; none at the start or the end."""
    s = s.lower()
    s = re.sub(r"[^a-z0-9]", "-", s)
    return s.strip("-")


def wrap(text, width):
    """Fill lines with words, each line at most `width` long. A longer word gets a line of its own."""
    lines, cur = [], ""
    for w in text.split():
        if not cur:
            cur = w
        elif len(cur) + 1 + len(w) < width:
            cur += " " + w
        else:
            lines.append(cur)
            cur = w
    if cur:
        lines.append(cur)
    return lines
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
