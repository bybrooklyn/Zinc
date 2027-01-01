from datetime import date

from . import gateway, members, run

everyone = members.load("data/members.json")
run.run_billing(date.today(), everyone, gateway.Live(), members.Ledger("data/ledger.json"))
members.save("data/members.json", everyone)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
