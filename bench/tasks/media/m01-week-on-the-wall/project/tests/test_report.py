import unittest
from datetime import date

import report


class ReportTest(unittest.TestCase):
    def test_struck_out_week(self):
        text = '\n'.join(report.lines(date(2026, 3, 9)))
        self.assertIn('Badminton', text)
        self.assertNotIn('Cooking Circle', text)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
