import os
import tempfile
import unittest

from breaks import daemon
from breaks.panel import Panel


class PanelTest(unittest.TestCase):
    def test_save_reaches_the_daemon(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "settings.json")
            p = Panel(path)
            p.set("every_minutes", "50")
            self.assertTrue(p.save())
            self.assertEqual(daemon.load(path)["every_minutes"], 50)


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
