_SIGNS = [
    (1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"),
    (50, "L"), (40, "XL"), (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I"),
]


def to_roman(n):
    """A whole number from 1 to 3999 as a Roman numeral. ValueError for anything else, True and False too."""
    if not isinstance(n, int) or isinstance(n, bool) or n < 1 or n > 3999:
        raise ValueError(f"not a number from 1 to 3999: {n!r}")
    out = []
    for value, sign in _SIGNS:
        while n >= value:
            out.append(sign)
            n -= value
    return "".join(out)


def from_roman(s):
    """A numeral in capital letters, written the usual way, as a number. ValueError for any other text."""
    at, total = 0, 0
    for value, sign in _SIGNS:
        while s.startswith(sign, at):
            total += value
            at += len(sign)
    if not s or at != len(s) or to_roman(total) != s:
        raise ValueError(f"not a Roman numeral: {s!r}")
    return total
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
