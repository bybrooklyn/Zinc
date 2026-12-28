"""python3 report.py NAME [first=YYYY-MM-DD last=YYYY-MM-DD]   runs reports/NAME.sql on school.db"""
import pathlib
import sqlite3
import sys

HERE = pathlib.Path(__file__).parent


def run(conn, name, params=None):
    sql = (HERE / "reports" / f"{name}.sql").read_text()
    return [tuple(r) for r in conn.execute(sql, params or {}).fetchall()]


if __name__ == "__main__":
    params = dict(a.split("=", 1) for a in sys.argv[2:])
    for row in run(sqlite3.connect(HERE / "school.db"), sys.argv[1], params):
        print(*row, sep="\t")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
