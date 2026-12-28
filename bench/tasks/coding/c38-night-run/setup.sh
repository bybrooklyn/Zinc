python3 - <<'PY'
import csv, json, os, random
r = random.Random(9)
os.makedirs("data", exist_ok=True)
kinds = ["bread", "roll", "cake", "pastry", "pie"]
with open("data/products.csv", "w", newline="") as f:
    w = csv.writer(f)
    w.writerow(["code", "name", "kind", "unit_cents", "crate_size"])
    for i in range(1400):
        k = r.choice(kinds)
        w.writerow([f"P{i:04d}", f"{k} no. {i}", k, r.randrange(40, 2200), r.choice([6, 10, 12, 24])])
with open("data/orders.jsonl", "w") as f:
    for i in range(1, 11001):
        f.write(json.dumps({"id": i, "shop": f"shop-{r.randrange(1, 180):03d}", "route": f"R{r.randrange(1, 9)}",
                            "code": f"P{r.randrange(1400):04d}", "qty": r.randrange(1, 40), "day": f"2026-06-{r.randrange(1, 8):02d}"}) + "\n")
PY
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
