import unittest

from labelpress.errors import NoReply
from labelpress.link import Link
from labelpress.session import Session


class Scripted:
    """Answers the n-th request with the n-th list of reports."""

    def __init__(self, *answers):
        self.answers, self.queue, self.sent = list(answers), [], []

    def write(self, data):
        self.sent.append(data)
        self.queue += self.answers.pop(0) if self.answers else []

    def read(self, size, timeout):
        return self.queue.pop(0) if self.queue else b""

    def close(self):
        pass


def session(dev):
    return Session(Link("fake", opener=lambda p: dev), timeout=0.01)


class T(unittest.TestCase):
    def test_status(self):
        d = Scripted([bytes([2, 1, 0, 1, 0, 31, 0, 0])])
        self.assertEqual(session(d).status()["head_temp"], 31)

    def test_silence(self):
        with self.assertRaises(NoReply):
            session(Scripted()).status()


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
