import unittest

import conf

TEXT = """
; the defaults
[*]
base = /srv
[web]
root = ${base}/web      # where the pages are
port = 8080
debug = Yes
[db]
root = ${base}/db
port = 0x1538
price = 5 $$
"""


class Conf(unittest.TestCase):
    def setUp(self):
        self.c = conf.Conf(TEXT)

    def test_sections(self):
        self.assertEqual(self.c.sections(), ["web", "db"])
        self.assertEqual(self.c.names("web"), ["root", "port", "debug", "base"])

    def test_get(self):
        self.assertEqual(self.c.get("web", "root"), "/srv/web")
        self.assertEqual(self.c.get("db", "price"), "5 $")
        self.assertEqual(self.c.get("web", "nope", fallback="x"), "x")
        with self.assertRaises(conf.NoName):
            self.c.get("web", "nope")

    def test_kinds(self):
        self.assertEqual(self.c.number("web", "port"), 8080)
        self.assertEqual(self.c.number("db", "port"), 5432)
        self.assertIs(self.c.flag("web", "debug"), True)

    def test_given(self):
        self.assertEqual(self.c.get("web", "root", given={"base": "/tmp"}), "/tmp/web")
        self.assertEqual(self.c.get("web", "port", given={"port": "9"}), "9")

    def test_pop(self):
        name, values = self.c.pop_section()
        self.assertEqual((name, values["root"]), ("web", "/srv/web"))
        self.assertEqual(self.c.sections(), ["db"])

    def test_other_section(self):
        c = conf.Conf("[a]\nx = 1\ny = ${x}2\n[b]\nz = ${a:y}3\n")
        self.assertEqual(c.get("b", "z"), "123")

    def test_circle(self):
        c = conf.Conf("[a]\nx = ${y}\ny = ${x}\n")
        with self.assertRaises(conf.ReferenceError_):
            c.get("a", "x")

    def test_errors_have_lines(self):
        with self.assertRaises(conf.ParseError) as e:
            conf.Conf("[a]\nx = 1\nwhat\n")
        self.assertEqual(e.exception.line, 3)


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
