#!/usr/bin/env python3
"""Cut list for the workshop.  python3 cut.py order.csv plan.csv"""
import csv
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def read_stock():
    stock = {}
    with open(os.path.join(HERE, 'stock.csv')) as f:
        for r in csv.DictReader(f):
            stock.setdefault(r['profile'], []).append((int(r['length_mm']), float(r['price_eur'])))
    return stock


def read_order(path):
    order = {}
    with open(path) as f:
        for r in csv.DictReader(f):
            order.setdefault(r['profile'], []).extend([int(r['length_mm'])] * int(r['qty']))
    return order


def pack(pieces, length):
    """Longest first, each on the first board that still has room."""
    boards = []
    for p in sorted(pieces, reverse=True):
        for b in boards:
            if sum(b) + p <= length:
                b.append(p)
                break
        else:
            boards.append([p])
    return boards


def main(argv):
    if len(argv) != 3:
        print(__doc__)
        return 2
    stock, order = read_stock(), read_order(argv[1])
    rows, total = [], 0.0
    for profile, pieces in order.items():
        length, price = max(stock[profile])
        for board in pack(pieces, length):
            # a shorter board will do for what is on this one
            for shorter, p in sorted(stock[profile]):
                if sum(board) <= shorter:
                    use, cost = shorter, p
                    break
            rows.append((len(rows) + 1, profile, use, ' '.join(map(str, board))))
            total += cost
    with open(argv[2], 'w', newline='') as f:
        w = csv.writer(f)
        w.writerow(['board', 'profile', 'stock_mm', 'pieces'])
        w.writerows(rows)
    print(f'{len(rows)} boards, EUR {total:.2f}')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
