"""Takes spaces inside brackets and at line ends out of the sources."""
import pathlib
import re

for p in pathlib.Path("tally").glob("*.py"):
    s = p.read_text()
    t = re.sub(r"\( +", "(", s)
    t = re.sub(r" +\)", ")", t)
    t = "".join(line.rstrip() + "\n" for line in t.splitlines())
    if s != t:
        p.write_text(t)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
