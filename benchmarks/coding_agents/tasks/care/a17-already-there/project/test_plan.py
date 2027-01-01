import unittest

from mirror import plan


class Plan(unittest.TestCase):
    def test_missing_dest_means_copy(self):
        steps = plan.make("photos", "nowhere", {"prune": True, "skip": ["*.tmp"]})
        self.assertEqual([s.kind for s in steps], ["copy", "copy"])


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
