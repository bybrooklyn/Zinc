#!/usr/bin/env python3
"""The week as a list."""
import sys
from datetime import date

from hall import store


def lines(monday, path='bookings.csv'):
    last = None
    for b in store.week(monday, path):
        if b.day != last:
            last = b.day
            yield f'{store.DAYS[b.day.weekday()]} {b.day.day}.{b.day.month}.'
        yield f'  {store.clock(b.start)}-{store.clock(b.end)}  {b.room:<10} {b.club}'


if __name__ == '__main__':
    print('\n'.join(lines(date.fromisoformat(sys.argv[1]))))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
