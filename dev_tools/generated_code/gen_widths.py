#!/usr/bin/env python3
"""Writes src/app/terminal_chat/screen/widths.zig: which code points take no column of a terminal, and which take two."""
import pathlib
import unicodedata as u


def ranges(pick):
    out, gap = [], True
    for c in range(0x300, 0x110000):
        k = pick(c)
        if k is None:  # not assigned: it goes with its neighbours, so there are fewer ranges
            continue
        if k and not gap:
            out[-1][1] = c
        elif k:
            out.append([c, c])
        gap = not k
    return out


def zero(c):
    k = u.category(chr(c))
    if k == "Cn":
        return None
    # marks, invisible signs, and the vowels and finals of Hangul that join the letter before them
    return k in ("Mn", "Me", "Mc", "Cf") or 0x1160 <= c <= 0x11FF or 0xD7B0 <= c <= 0xD7FF


def wide(c):
    if u.category(chr(c)) == "Cn" and u.east_asian_width(chr(c)) == "N":
        return None if c < 0x1F000 else False
    return (u.east_asian_width(chr(c)) in "WF" and not zero(c)) or 0x1F1E6 <= c <= 0x1F1FF


def table(name, rows):
    cells = [f".{{ 0x{a:x}, 0x{b:x} }}," for a, b in rows]
    lines = ["    " + " ".join(cells[i : i + 5]) for i in range(0, len(cells), 5)]
    return f"pub const {name} = [_][2]u21{{\n" + "\n".join(lines) + "\n};\n"


root = pathlib.Path(__file__).resolve().parent.parent.parent
(root / "src/app/terminal_chat/screen/widths.zig").write_text(
    f"//! Columns of characters in a terminal, Unicode {u.unidata_version}. Made by dev_tools/generated_code/gen_widths.py.\n\n"
    "/// None: marks and signs that join the character before them, or do not show.\n"
    + table("zero", ranges(zero))
    + "\n/// Two: East Asian wide ones, emoji, and the halves of a flag.\n"
    + table("wide", ranges(wide))
)
