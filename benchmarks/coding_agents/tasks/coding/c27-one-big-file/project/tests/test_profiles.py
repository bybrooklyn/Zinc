import glob, unittest

import profiles


class T(unittest.TestCase):
    def test_examples_load(self):
        for path in glob.glob("examples/*.profile"):
            with open(path) as f:
                p, warnings = profiles.load(f.read())
            self.assertEqual(warnings, [])
            self.assertEqual(profiles.load(profiles.dump(p))[0], p)

    def test_change(self):
        p = profiles.new("mouse", "m")
        q, _ = profiles.change(p, ["dpi=1600"])
        self.assertEqual((p["dpi"] != 1600, q["dpi"]), (True, 1600))

    def test_all_errors_at_once(self):
        with self.assertRaises(profiles.ProfileError) as c:
            profiles.load("kind = pad\nname = x\nvibration = lots\ngyro = sideways\n")
        self.assertEqual(len(c.exception.problems), 2)


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
