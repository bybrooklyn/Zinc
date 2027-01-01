import unittest

from hall import bookings, export, pricing


class Hall(unittest.TestCase):
    def test_book_and_conflict(self):
        rows = []
        bookings.add(rows, "studio_one", "2026-11-02", "10:00", "12:00", "a@example.org")
        with self.assertRaises(bookings.Conflict):
            bookings.add(rows, "studio_one", "2026-11-02", "11:00", "13:00", "b@example.org")

    def test_longer_costs_more(self):
        self.assertLess(pricing.price("kitchen", "2026-11-02", "10:00", "11:00"), pricing.price("kitchen", "2026-11-02", "10:00", "13:00"))

    def test_sheet_has_a_header(self):
        self.assertTrue(export.to_csv([]).startswith("id,venue"))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
