"""Temperature through a layered wall.  python3 heat.py cases/wall.json [out.csv]"""
import sys

from sim.case import load
from sim.output import write_csv
from sim.solver import simulate


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    case = load(argv[1])
    frames = simulate(case)
    out = argv[2] if len(argv) > 2 else 'out.csv'
    write_csv(out, case, frames)
    print(f'{case.name}: {len(case.x)} cells, {len(frames)} times -> {out}')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
