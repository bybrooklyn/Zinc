# tidy up the names people typed into the club list

def tidy(name):
    name.strip()
    name.title()
    return name

for raw in ["  maria lopez", "TOM BAKER  ", "li wei"]:
    print("[" + tidy(raw) + "]")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
