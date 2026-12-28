"""python3 shed.py lend TOOL MEMBER --on DATE | return TOOL --on DATE"""
import argparse
import datetime
import sqlite3
import sys

LOAN_DAYS = 14
FEE_PER_DAY = 50  # pence


def days(a, b):
    return (datetime.date.fromisoformat(b) - datetime.date.fromisoformat(a)).days


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("command", choices=("lend", "return"))
    p.add_argument("tool", type=int)
    p.add_argument("member", type=int, nargs="?")
    p.add_argument("--on", default=datetime.date.today().isoformat())
    a = p.parse_args(argv)
    db = sqlite3.connect("shed.db")
    if a.command == "lend":
        if db.execute("select 1 from loans where tool_id=? and returned is null", (a.tool,)).fetchone():
            sys.exit("already out")
        db.execute("insert into loans (tool_id, member_id, taken_out) values (?,?,?)", (a.tool, a.member, a.on))
    else:
        loan = db.execute("select id, taken_out from loans where tool_id=? order by id desc", (a.tool,)).fetchone()
        if not loan:
            sys.exit("never lent")
        db.execute("update loans set returned=? where id=?", (a.on, loan[0]))
        late = days(loan[1], a.on) - LOAN_DAYS
        if late > 0:
            db.execute("insert into fees (loan_id, pence) values (?,?)", (loan[0], late * FEE_PER_DAY))
    db.commit()


if __name__ == "__main__":
    main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
