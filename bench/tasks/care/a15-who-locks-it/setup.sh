# the database of version 1, in use since long before the program became version 2
python3 - <<'END'
import sqlite3
db = sqlite3.connect("stock.db")
db.execute("CREATE TABLE items (name TEXT PRIMARY KEY, count INTEGER NOT NULL)")
db.executemany("INSERT INTO items VALUES (?, ?)", [("wood screws 4x40", 1350), ("wood screws 5x60", 420), ("wall plugs 8", 975), ("hinges, brass", 38), ("wood glue 750 g", 16), ("sandpaper 120", 210), ("oak dowels 10", 0), ("door handles", 27), ("felt pads", 640)])
db.commit()
db.close()
END
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
