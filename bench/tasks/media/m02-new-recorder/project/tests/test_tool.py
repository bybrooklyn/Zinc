import os
import tempfile
import unittest
from array import array

from audio import edit, wav


class ToolTest(unittest.TestCase):
    def test_round_trip_and_trim(self):
        s = wav.Sound(8000, 1, 16, array('h', range(-4000, 4000)))
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, 'a.wav')
            wav.save(p, s)
            back = wav.load(p)
        self.assertEqual(back.samples, s.samples)
        self.assertEqual(edit.trim(back, 0.25, 0.5).frames, 2000)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
