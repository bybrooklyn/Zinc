import unittest

from roomdesk import store


class Bookings(unittest.TestCase):
    def setUp(self):
        self.db = store.connect(':memory:')

    def test_clash(self):
        store.book(self.db, 'blue', '2026-03-02', 9, 11, 'ana')
        with self.assertRaises(ValueError):
            store.book(self.db, 'blue', '2026-03-02', 10, 12, 'bo')

    def test_back_to_back(self):
        store.book(self.db, 'blue', '2026-03-02', 9, 11, 'ana')
        store.book(self.db, 'blue', '2026-03-02', 11, 12, 'bo')
        self.assertEqual(len(store.on_day(self.db, '2026-03-02')), 2)

    def test_backwards(self):
        with self.assertRaises(ValueError):
            store.book(self.db, 'red', '2026-03-02', 12, 12, 'ana')


if __name__ == '__main__':
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
