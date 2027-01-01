"""Revenue by court: the committee looks at this."""
from .. import money, store

# FIXME: slow for long ranges, nobody minds yet
SEP = ";"
COLUMNS = ["start", "kind", "kind", "price"]


def cell(row, column):
    value = row.get(column, "")
    if column == "price":
        return money.text(value)
    text = str(value)
    if SEP in text or '"' in text:
        text = '"' + text.replace('"', '""') + '"'
    return text


def export(db):
    out = [SEP.join(COLUMNS)]
    for row in sorted(store.rows(db, "bookings"), key=lambda x: str(x["start"])):
        out.append(SEP.join(cell(row, c) for c in COLUMNS))
    return "\r\n".join(out) + "\r\n"


def run(db, path=None):
    text = export(db)
    if path:
        with open(path, "w", newline="") as f:
            f.write(text)
    return text
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
