"""pocketkv 2.0: a small key-value store in memory with expiry."""
import time

__version__ = "2.0.0"


class Store:
    def __init__(self, clock=time.time):
        self._clock = clock
        self._data = {}  # key -> (value, deadline in seconds or None)

    def _live(self, key):
        item = self._data.get(key)
        if item and item[1] is not None and item[1] <= self._clock():
            del self._data[key]
            return None
        return item

    def get(self, key, default=None):
        item = self._live(key)
        return default if item is None else item[0]

    def set(self, key, value, *, ttl_ms=None):
        if not isinstance(value, str):
            raise TypeError("values are str")
        self._data[key] = (value, None if ttl_ms is None else self._clock() + ttl_ms / 1000)

    def add(self, key, value, *, ttl_ms=None):
        """Sets only when the key is free. Says whether it did."""
        if self._live(key) is not None:
            return False
        self.set(key, value, ttl_ms=ttl_ms)
        return True

    def delete(self, key):
        return self._data.pop(key, None) is not None

    def incr(self, key, *, by=1):
        item = self._live(key)
        n = int(item[0]) + by if item else by
        self._data[key] = (str(n), item[1] if item else None)
        return str(n)

    def keys(self, prefix=""):
        """The live keys, one at a time, straight from the table."""
        for k in self._data:
            if k.startswith(prefix):
                item = self._data[k]
                if item[1] is None or item[1] > self._clock():
                    yield k


def open(clock=time.time):
    return Store(clock)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
