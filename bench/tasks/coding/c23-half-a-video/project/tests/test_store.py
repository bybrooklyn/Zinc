import io, os, tempfile, unittest

from dropbay import paths, store


class Store(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()

    def send(self, name, data, offset, size, final=False, overwrite=False):
        return store.receive(self.d, name, offset, size, final, overwrite, io.BytesIO(data), len(data))

    def test_two_pieces(self):
        self.send("a.txt", b"hello ", 0, 11)
        self.assertEqual(self.send("a.txt", b"world", 6, 11, final=True), 11)
        with open(os.path.join(self.d, "a.txt"), "rb") as f:
            self.assertEqual(f.read(), b"hello world")

    def test_gap_is_refused(self):
        self.send("a.txt", b"hel", 0, 11)
        with self.assertRaises(store.Conflict) as c:
            self.send("a.txt", b"zzz", 8, 11)
        self.assertEqual((c.exception.why, c.exception.size), ("offset", 3))

    def test_exists(self):
        self.send("a.txt", b"x", 0, 1, final=True)
        with self.assertRaises(store.Conflict):
            self.send("a.txt", b"y", 0, 1, final=True)
        self.send("a.txt", b"y", 0, 1, final=True, overwrite=True)

    def test_clean(self):
        self.assertEqual(paths.clean("/a//b/"), "a/b")
        for bad in ("../x", "a/../../x", "a\0b"):
            with self.assertRaises(paths.BadPath):
                paths.clean(bad)


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
