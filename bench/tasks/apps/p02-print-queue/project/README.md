# print desk

`python3 app.py spool/jobs.json` shows the queue on the desk terminal.
Keys: arrows or j/k move, c cancels the selected job (it is only marked; the spooler removes it), q quits.

`python3 app.py spool/jobs.json --plain` prints one job per line, tab separated. The billing script reads that.

- `jobs.py`   reads the spool file
- `screen.py` draws
- `app.py`    keys and the terminal. `App(jobs, out, size)`: `out` is where the escape codes are written,
  `size()` gives `(columns, rows)` of the terminal now. `key(name)` takes "up", "down", "j", "k", "c";
  `draw()` paints the screen; `resize()` is what to call when the window changed; it paints again.

The selected job has `>` in front of it.

Tests: `python3 -m unittest`
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
