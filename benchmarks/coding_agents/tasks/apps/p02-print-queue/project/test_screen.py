import io
import unittest

import app
import jobs as spool


def some(n):
    return [spool.Job(100 + i, f"file{i}.pdf", "ana", i + 1, "queued") for i in range(n)]


class ScreenTest(unittest.TestCase):
    def test_draws_the_jobs(self):
        out = io.StringIO()
        app.App(some(3), out, lambda: (80, 10)).draw()
        self.assertIn("file2.pdf", out.getvalue())
        self.assertIn("3 jobs, 3 waiting", out.getvalue())

    def test_cancel_marks_the_selected_one(self):
        a = app.App(some(3), io.StringIO(), lambda: (80, 10))
        a.key("down")
        a.key("c")
        self.assertEqual([j.state for j in a.jobs], ["queued", "cancel", "queued"])


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
