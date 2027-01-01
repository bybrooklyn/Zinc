import datetime, os, unittest
from library import open_loans, total_owed_cents

DB = os.environ.get('LIBRARY_DB')


@unittest.skipUnless(DB, 'no database')
class Loans(unittest.TestCase):
    def test_only_what_is_out(self):
        self.assertEqual(open_loans(DB, 'ada'), ['Middlemarch', 'Emma'])

    def test_owed(self):
        self.assertEqual(total_owed_cents(DB, 'ada', datetime.date(2027, 2, 1)), 110)

    def test_nobody(self):
        self.assertEqual(open_loans(DB, 'nobody'), [])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
