import unittest

from app import db
from app.web import App


class Web(unittest.TestCase):
    def setUp(self):
        self.app = App(db.connect())
        self.token = self.app.handle("POST", "/login", body="sam")[1]

    def test_new_and_follow(self):
        status, code = self.app.handle("POST", "/new", self.token, "https://example.org/a")
        self.assertEqual(status, 201)
        self.assertEqual(self.app.handle("GET", "/l/" + code), (302, "https://example.org/a"))
        self.assertEqual(self.app.handle("GET", "/hits/" + code, self.token), (200, "1"))

    def test_unknown(self):
        self.assertEqual(self.app.handle("GET", "/l/nothing")[0], 404)


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
