from . import pricing, times


class Conflict(Exception):
    pass


def active(rows):
    return [r for r in rows if r.get("state") != "cancelled"]


def conflicts(rows, venue, day, start, end):
    """The bookings that are in the way of this one."""
    a, b = times.span(day, start, end)
    out = []
    for r in active(rows):
        if r["venue"] != venue:
            continue
        c, d = times.span(r["date"], r["start"], r["end"])
        if a <= d and c <= b:
            out.append(r)
    return out


def add(rows, venue, day, start, end, who, charity=False):
    """Appends a booking to rows and returns it."""
    hit = conflicts(rows, venue, day, start, end)
    if hit:
        raise Conflict(f"taken by {hit[0]['id']}")
    n = 1 + max((int(r["id"][1:]) for r in rows), default=0)
    row = {"id": f"B{n:04d}", "venue": venue, "date": day, "start": start, "end": end, "who": who,
           "charity": charity, "state": "booked", "price": pricing.price(venue, day, start, end, charity)}
    rows.append(row)
    return row


def cancel(rows, booking_id):
    for r in rows:
        if r["id"] == booking_id and r.get("state") != "cancelled":
            r["state"] = "cancelled"
            r.pop("price", None)
            return r
    raise KeyError(booking_id)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
