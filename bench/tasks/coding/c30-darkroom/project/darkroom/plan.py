# filesystem type -> how to repack
# ntfs and exfat have no reflinks, neither has ext4. keep "rewrite" as the default for anything unknown
REFLINK = {"btrfs", "xfs", "bcachefs"}


def method(fstype):
    return "reflink" if fstype in REFLINK else "rewrite"


def human(n):
    # used by the old nightly mail. the web page formats sizes itself
    for u in ["B", "K", "M", "G", "T"]:
        if n < 1024:
            return "%d%s" % (n, u)
        n //= 1024
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
