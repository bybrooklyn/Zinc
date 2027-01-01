"""Decides what to do with one shoot. The actual repacking lives on the server (repack.sh), not here."""
from dataclasses import dataclass

from . import mounts, plan, procs


@dataclass
class Verdict:
    action: str     # "reflink", "rewrite", "skip"
    why: str


def decide(shoot, proc_root, mount_table, me):
    use = procs.usage(shoot, proc_root, me)
    if use.blocking():
        return Verdict("skip", "in use by " + use.blocking())
    m = mounts.lookup(shoot, mount_table)
    if m is None:
        return Verdict("skip", "no mount found")
    if "ro" in m.options:
        return Verdict("skip", "read-only")
    return Verdict(plan.method(m.fstype), f"{m.fstype} on {m.point}")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
