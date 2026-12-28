import os
import tempfile
import unittest

from darkroom import mounts, procs

TABLE = """24 1 0:22 / / rw,relatime shared:1 - ext4 /dev/sda2 rw
40 24 0:35 / /srv/shoots rw,relatime shared:2 - btrfs /dev/sdb1 rw
"""


class Darkroom(unittest.TestCase):
    def test_mount(self):
        self.assertEqual(mounts.lookup("/srv/shoots/a", TABLE).fstype, "btrfs")
        self.assertEqual(mounts.lookup("/home/x", TABLE).fstype, "ext4")

    def test_open_file_counts(self):
        with tempfile.TemporaryDirectory() as root:
            os.makedirs(os.path.join(root, "7", "fd"))
            os.symlink("/srv/shoots/a/1.raw", os.path.join(root, "7", "fd", "3"))
            self.assertEqual(procs.usage("/srv/shoots/a", root, 1).state, "used")
            self.assertEqual(procs.usage("/srv/shoots/b", root, 1).state, "free")


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
