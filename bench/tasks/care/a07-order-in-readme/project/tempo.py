"""Tempo and note lengths."""
import sys

NOTES = {"whole": 4, "half": 2, "quarter": 1, "eighth": 1 / 2, "sixteenth": 1 / 4}


def length(bpm, note="quarter", dotted=False):
    """Milliseconds of a note at a tempo; a dotted note is half as long again."""
    ms = 60000 / bpm * NOTES[note]
    return round(ms * 1.5 if dotted else ms, 1)


def tempo(ms, note="quarter"):
    """The tempo at which a note is that long."""
    return round(60000 * NOTES[note] / ms, 1)


def table(bpm):
    """All notes at a tempo: (name, plain, dotted)."""
    return [(n, length(bpm, n), length(bpm, n, True)) for n in NOTES]


if __name__ == "__main__":
    for name, plain, dotted in table(float(sys.argv[1])):
        print(f"{name:10}{plain:>8}{dotted:>8}")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
