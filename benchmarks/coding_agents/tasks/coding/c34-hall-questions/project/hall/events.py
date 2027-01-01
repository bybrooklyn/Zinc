"""A very small bus: what happens in the store is told to whoever listens."""

_listeners = {}


def listen(name, function):
    _listeners.setdefault(name, []).append(function)


def emit(name, **details):
    for function in _listeners.get(name, []):
        function(**details)


def clear():
    _listeners.clear()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
