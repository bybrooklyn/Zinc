"""The spreadsheet the treasurer gets every night. Cancelled bookings are left out."""
import csv
import io

COLUMNS = ("id", "venue", "date", "start", "end", "who", "pounds")


def pounds(pence):
    return f"{pence // 100}.{pence % 100:02d}"


def rows_for_sheet(rows):
    out = []
    for r in rows:
        line = [r["id"], r["venue"], r["date"], r["start"], r["end"], r["who"], pounds(r["price"])]
        if r.get("state") == "cancelled":
            continue
        out.append(line)
    return out


def to_csv(rows):
    buf = io.StringIO()
    w = csv.writer(buf, lineterminator="\n")
    w.writerow(COLUMNS)
    w.writerows(rows_for_sheet(rows))
    return buf.getvalue()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
