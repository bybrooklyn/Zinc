import argparse

from club import db

p = argparse.ArgumentParser()
p.add_argument('data')
p.add_argument('command', choices=['add'])
p.add_argument('name')
p.add_argument('password')
p.add_argument('--role', default='member')
a = p.parse_args()
con = db.connect(a.data)
db.kiosk_key(a.data)
print('member', db.add_member(con, a.name, a.password, a.role))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
