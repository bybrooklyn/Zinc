"""The limits of one batch."""
from .names import pretty


class Over(Exception):
    pass


class Tally:
    def __init__(self, limits):
        self.limits = limits
        self.files = 0
        self.bytes = 0

    def admit(self, name, size):
        if size > self.limits.file_bytes:
            raise Over(f"{name} is too big ({pretty(size)})")
        if self.files >= self.limits.files - 1:
            raise Over(f"too many files in one batch (limit {self.limits.files})")
        if self.bytes + size > self.limits.batch_bytes:
            raise Over("the batch is too big")
        self.files += 1
        self.bytes += size

    def left(self):
        return self.limits.files - self.files
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
