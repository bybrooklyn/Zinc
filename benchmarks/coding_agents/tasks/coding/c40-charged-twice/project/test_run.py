import unittest
from datetime import date

from app.members import Ledger
from app.run import run_billing


class Ok:
    def __init__(self):
        self.n = 0

    def charge(self, member_id, cents, key):
        self.n += 1
        return self.n


class Billing(unittest.TestCase):
    def test_due_is_charged_once(self):
        m = [{"id": "M1", "plan": "basic", "active": True, "billing_day": 5, "next_due": "2026-03-05"}]
        g = Ok()
        run_billing(date(2026, 3, 5), m, g, Ledger())
        run_billing(date(2026, 3, 6), m, g, Ledger())
        self.assertEqual((g.n, m[0]["next_due"]), (1, "2026-04-05"))


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
