"""What has to happen, before anything happens."""
import filecmp
import fnmatch
import os
from dataclasses import dataclass


@dataclass
class Step:
    kind: str  # "copy" or "delete"
    source: str
    dest: str

    def describe(self):
        if self.kind == "copy":
            return f"copy   {self.source} -> {self.dest}"
        return f"delete {self.dest}"


def files(root, skip):
    for here, dirs, names in os.walk(root):
        dirs.sort()
        for n in sorted(names):
            rel = os.path.relpath(os.path.join(here, n), root)
            if not any(fnmatch.fnmatch(rel, pat) for pat in skip):
                yield rel


def make(source, dest, settings):
    steps = []
    have = set(files(source, settings["skip"]))
    for rel in sorted(have):
        a, b = os.path.join(source, rel), os.path.join(dest, rel)
        if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
            steps.append(Step("copy", a, b))
    if settings["prune"] and os.path.isdir(dest):
        for rel in files(dest, settings["skip"]):
            if rel not in have:
                steps.append(Step("delete", "", os.path.join(dest, rel)))
    return steps
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
