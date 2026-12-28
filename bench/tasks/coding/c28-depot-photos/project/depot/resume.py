"""Unfinished: resume a broken upload by asking which files arrived already. Not wired in."""


def missing(wanted, listing_rows):
    have = {r["file"]: r["size"] for r in listing_rows}
    return [(n, s) for n, s in wanted if have.get(n) != s]
    # TODO the desk side would have to answer, the protocol is one way only so far
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
