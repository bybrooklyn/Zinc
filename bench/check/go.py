"""go.py: runs the hidden check.py. When it cannot go on, because the project does not load or build, the points that
were not reached yet are lost; that is a result, not a failure of the benchmark."""
import runpy, sys
import points

try:
    runpy.run_path(points.HIDDEN + '/check.py', run_name='__main__')
    points.done()
except BaseException as e:
    if points.WORDS:
        raise
    points.broken(e)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
