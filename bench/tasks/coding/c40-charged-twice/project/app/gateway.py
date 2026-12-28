"""The payment service."""
from .errors import Timeout


class Live:
    def charge(self, member_id, cents, key):
        raise Timeout("no network here")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
