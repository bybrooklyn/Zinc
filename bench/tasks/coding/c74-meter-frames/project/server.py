"""Collects readings from the meters."""
import struct


class Session:
    """One connection. feed() gets whatever recv() returned; tick() is called about once a second."""

    def __init__(self, store, now):
        self.store = store      # store(meter_id, time, value)
        self.closed = False

    def feed(self, data, now):
        if data[:2] != b'\xaa\x55':
            return
        kind, length = data[2], struct.unpack('>H', data[3:5])[0]
        payload = data[5:5 + length]
        if kind == 1:
            meter, when, value = struct.unpack('>III', payload)
            self.store(meter, when, value)

    def tick(self, now):
        pass
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
