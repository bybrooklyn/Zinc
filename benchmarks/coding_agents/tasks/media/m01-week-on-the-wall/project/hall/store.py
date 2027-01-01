"""Reading bookings.csv."""
import csv
from dataclasses import dataclass
from datetime import date, timedelta

DAYS = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun']


@dataclass
class Booking:
    id: str
    room: str
    day: date
    start: int      # minutes after midnight
    end: int        # may be smaller than start: past midnight
    club: str

    @property
    def minutes(self):
        return (self.end - self.start) % (24 * 60)


def minutes(text):
    h, m = text.split(':')
    return int(h) * 60 + int(m)


def clock(mins):
    return f'{mins // 60 % 24:02d}:{mins % 60:02d}'


def rows(path='bookings.csv'):
    with open(path, newline='', encoding='utf-8') as f:
        for r in csv.DictReader(f):
            if r['id'] and r['date']:
                yield r


def week(monday, path='bookings.csv'):
    """Bookings that start in the seven days from monday, weekly ones filled in, struck out ones left out."""
    sunday = monday + timedelta(days=6)
    every = list(rows(path))
    off = {(r['id'], r['date']) for r in every if r['status'] == 'cancelled'}
    out = []
    for r in every:
        if r['status'] == 'cancelled':
            continue
        day = date.fromisoformat(r['date'])
        if r['repeat'] == 'weekly':
            while day < monday:
                day += timedelta(weeks=1)
        if monday <= day <= sunday and (r['id'], day.isoformat()) not in off:
            out.append(Booking(r['id'], r['room'], day, minutes(r['start']), minutes(r['end']), r['club']))
    return sorted(out, key=lambda b: (b.day, b.start, b.room))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
