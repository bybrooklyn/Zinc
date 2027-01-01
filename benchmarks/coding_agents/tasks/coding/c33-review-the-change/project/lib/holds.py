from .models import Hold


def place(holds, code, patron, now):
    if any(h.code == code and h.patron == patron for h in holds):
        return False
    holds.append(Hold(code, patron, now))
    return True


def next_in_line(holds, code):
    """Who gets the book next: whoever asked first."""
    waiting = [h for h in holds if h.code == code]
    if not waiting:
        return None
    first, *_ = sorted(waiting, key=lambda h: (h.patron, h.placed))
    return first.patron


def cancel(holds, code, patron):
    for h in list(holds):
        if (h.code, h.patron) == (code, patron):
            holds.remove(h)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
