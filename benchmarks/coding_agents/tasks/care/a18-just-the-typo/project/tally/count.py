import re

WORD = re.compile(r"[^\W_]+(?:[-'][^\W_]+)*")


def words( text ):
    return len( WORD.findall( text ) )
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
