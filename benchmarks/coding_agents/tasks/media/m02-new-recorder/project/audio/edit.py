"""What we do with a sound once it is loaded."""
import math
from array import array

from .wav import Sound

FULL = 32768


def peak_db(s):
    top = max((abs(x) for x in s.samples), default=0)
    return 20 * math.log10(top / FULL) if top else float('-inf')


def trim(s, start, end):
    a, b = (int(round(t * s.rate)) * s.channels for t in (start, end))
    return Sound(s.rate, s.channels, s.bits, s.samples[a:b])


def normalize(s, db=-1.0):
    now = peak_db(s)
    if now == float('-inf'):
        return s
    gain = 10 ** ((db - now) / 20)
    out = array('h', (max(-FULL, min(FULL - 1, int(round(x * gain)))) for x in s.samples))
    return Sound(s.rate, s.channels, s.bits, out)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
