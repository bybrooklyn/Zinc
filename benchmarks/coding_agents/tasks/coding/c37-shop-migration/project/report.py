#!/usr/bin/env python3
"""report.py [DB]: what each customer has spent, the biggest first."""
import sqlite3
import sys


def main(path="shop.db"):
    db = sqlite3.connect(path)
    rows = db.execute("""
        SELECT c.id, c.name, c.email, COALESCE(SUM(o.total), 0), COUNT(o.id)
        FROM customers c LEFT JOIN orders o ON o.customer_id = c.id
        GROUP BY c.id ORDER BY COALESCE(SUM(o.total), 0) DESC, c.id
    """)
    for cid, name, email, spent, n in rows:
        main_address = (email or "").replace(",", ";").split(";")[0].strip()
        print(f"{cid:4} {name:20} {main_address or '-':36} {n:3} {spent:9.2f}")
    orphans = db.execute("""SELECT COUNT(*), COALESCE(SUM(total), 0) FROM orders o
        WHERE NOT EXISTS (SELECT 1 FROM customers c WHERE c.id = o.customer_id)""").fetchone()
    print(f"without a customer: {orphans[0]} orders, {orphans[1]:.2f}")


if __name__ == "__main__":
    main(*sys.argv[1:2])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
