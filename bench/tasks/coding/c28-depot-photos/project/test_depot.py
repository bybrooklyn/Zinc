import os
import socket
import tempfile
import unittest

from depot import config, intake, send, wire


class Depot(unittest.TestCase):
    def test_one_file(self):
        a, b = socket.socketpair()
        with tempfile.TemporaryDirectory() as d, a, b:
            a.sendall(wire.head("x.txt", 3) + b"abc" + wire.end())
            self.assertEqual(intake.receive(b, d, config.Limits()), 1)
            with open(os.path.join(d, "x.txt"), "rb") as f:
                self.assertEqual(f.read(), b"abc")

    def test_collect_refuses_links(self):
        with tempfile.TemporaryDirectory() as d:
            open(os.path.join(d, "t"), "w").close()
            os.symlink(os.path.join(d, "t"), os.path.join(d, "l"))
            with self.assertRaises(send.Unsendable):
                send.collect(["l"], d)


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
