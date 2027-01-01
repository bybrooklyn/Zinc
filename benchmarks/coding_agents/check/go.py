"""go.py: runs the hidden check.py. When it cannot go on, because the project does not load or build, the points that
were not reached yet are lost; that is a result, not a failure of the benchmark.

A project's code that the check runs must not write the verdict. So it goes out on a descriptor of ours that no program
the check starts inherits or can open (we are not dumpable), with a word that came on stdin and is in no file."""
import ctypes, os, runpy, sys
import points

token = sys.stdin.readline().strip()
os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
ctypes.CDLL(None).prctl(4, 0, 0, 0, 0)  # PR_SET_DUMPABLE
points.channel(os.dup(1), token)
os.dup2(2, 1)

try:
    runpy.run_path(points.HIDDEN + '/check.py', run_name='__main__')
    points.done()
except BaseException as e:
    if points.WORDS:
        raise
    points.broken(e)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
