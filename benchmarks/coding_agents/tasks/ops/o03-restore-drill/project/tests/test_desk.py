import tempfile
import unittest

from studio import db, desk, phones


class Desk(unittest.TestCase):
    def test_phone_round_trip(self):
        with tempfile.TemporaryDirectory() as d:
            desk.sign_up(d, 'Ida', '0400 000 111')
            blob = db.connect(d).execute('SELECT phone FROM member').fetchone()[0]
            self.assertNotIn(b'0400', blob)
            self.assertEqual(phones.unseal(d, blob), '0400 000 111')


if __name__ == '__main__':
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
