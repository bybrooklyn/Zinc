# tally

Counts the words of text files.

    python3 -m tally notes.txt

## For contributors

Every change, however small, goes with:

1. a new patch number in `tally/__init__.py`, `setup.cfg` and `docs/conf.ini`;
2. an entry at the top of `CHANGELOG.md`;
3. a run of `python3 tools/tidy.py`, which puts every file into shape.

`python3 -m unittest` must pass.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
