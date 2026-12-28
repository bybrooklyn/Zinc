import datetime, unittest
from library import due, fine_cents

D = datetime.date


class Dates(unittest.TestCase):
    def test_plain(self):
        self.assertEqual(due(D(2027, 1, 4)), D(2027, 1, 25))

    def test_never_on_a_sunday(self):
        self.assertEqual(due(D(2027, 1, 10)), D(2027, 2, 1))  # 21 days on is a Sunday

    def test_saturday_stays(self):
        self.assertEqual(due(D(2027, 1, 9)), D(2027, 1, 30))

    def test_fine_capped(self):
        self.assertEqual(fine_cents(D(2027, 1, 1), D(2027, 12, 1)), 500)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
