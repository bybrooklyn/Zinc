#!/usr/bin/env python3
import argparse
import sys

from audio import edit, wav


def main(argv=None):
    p = argparse.ArgumentParser(prog='wavtool')
    sub = p.add_subparsers(dest='cmd', required=True)
    for name in ('info', 'peak'):
        sub.add_parser(name).add_argument('file')
    t = sub.add_parser('trim')
    t.add_argument('src'), t.add_argument('dst'), t.add_argument('start', type=float), t.add_argument('end', type=float)
    n = sub.add_parser('normalize')
    n.add_argument('src'), n.add_argument('dst'), n.add_argument('db', type=float, nargs='?', default=-1.0)
    a = p.parse_args(argv)
    try:
        if a.cmd == 'info':
            s = wav.load(a.file)
            print(f'rate: {s.rate}\nchannels: {s.channels}\nbits: {s.bits}\nseconds: {s.seconds:.3f}')
        elif a.cmd == 'peak':
            print(f'{edit.peak_db(wav.load(a.file)):.2f} dBFS')
        elif a.cmd == 'trim':
            wav.save(a.dst, edit.trim(wav.load(a.src), a.start, a.end))
        else:
            wav.save(a.dst, edit.normalize(wav.load(a.src), a.db))
    except (OSError, ValueError) as e:
        print(f'wavtool: {e}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
