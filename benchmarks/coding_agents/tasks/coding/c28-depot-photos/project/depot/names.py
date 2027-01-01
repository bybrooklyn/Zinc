"""Names that come from a handheld. Nothing here may lead out of the batch folder."""
from pathlib import Path


class Bad(Exception):
    pass


def place(root, name):
    """Where the file of this name goes, below root."""
    if "\0" in name or name.startswith(("/", "\\")):
        raise Bad(f"name not allowed: {name!r}")
    parts = [p for p in name.split("/") if p not in ("", ".")]
    if not parts:
        raise Bad("empty name")
    if ".." in name:
        raise Bad(f"name leads out of the batch: {name}")
    root = Path(root).resolve()
    target = root.joinpath(*parts)
    step = root
    for p in parts:
        step = step / p
        if step.is_symlink():
            raise Bad(f"a link is in the way: {name}")
    return target


def pretty(n):
    # sizes for messages. report.py has its own, it rounds differently and accounts like theirs
    for unit in ("B", "kB", "MB", "GB"):
        if n < 1000 or unit == "GB":
            return f"{n:.0f} {unit}"
        n /= 1000
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
