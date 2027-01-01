python3 - <<'PY'
import random, sqlite3
db = sqlite3.connect("shop.db")
db.executescript("""
CREATE TABLE customers(id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT, phone TEXT);
CREATE TABLE orders(id INTEGER PRIMARY KEY, customer_id INTEGER, total REAL, placed TEXT);
CREATE INDEX orders_by_customer ON orders(customer_id);
""")
r = random.Random(4)
first = "Ana Ben Carla Dmitri Edith Farid Greta Hugo Ines Jonas Kaja Luis Mira Nils Olga Pavel".split()
last = "Berg Costa Dahl Egger Fuchs Grau Holm Ivanova Jung Kraus".split()
for i in range(1, 121):
    n = f"{r.choice(first)} {r.choice(last)}"
    u = n.lower().replace(" ", ".")
    kind = r.random()
    email = f"{u}{i}@example.org"
    if kind < .08:
        email = None
    elif kind < .12:
        email = ""
    elif kind < .24:
        email = f"{u}{i}@example.org; {u}.work{i}@example.com"
    elif kind < .30:
        email = f"{u}{i}@example.org, {u}{i}@example.org"
    db.execute("INSERT INTO customers VALUES(?,?,?,?)", (i, n, email, f"030 {r.randrange(1000000, 9999999)}"))
for i in range(1, 601):
    who = r.randrange(1, 121)
    if i % 97 == 0:
        who = 500 + i  # customer deleted long ago
    if i % 131 == 0:
        who = None
    total = None if i % 149 == 0 else r.choice([19.99, 4.35, 0.29, 1.15, 100.0, 57.81, 8.07, round(r.random() * 300, 2)])
    db.execute("INSERT INTO orders VALUES(?,?,?,?)", (i, who, total, f"2026-{r.randrange(1,13):02d}-{r.randrange(1,28):02d}"))
db.commit()
PY
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
