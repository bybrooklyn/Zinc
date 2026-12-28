import unittest
from datetime import date

from lib import fines, loans
from lib.models import Book


class Library(unittest.TestCase):
    def test_checkout_and_fine(self):
        all_loans = []
        loan = loans.checkout(all_loans, Book("a", "T", "A B"), 1, date(2026, 1, 1))
        self.assertEqual(loan.due, date(2026, 1, 22))
        self.assertEqual(fines.fine(loan, date(2026, 1, 22)), 0)


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
