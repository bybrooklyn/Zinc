import argparse

from club.web import make_server

p = argparse.ArgumentParser()
p.add_argument('--data', required=True)
p.add_argument('--port', type=int, default=8300)
a = p.parse_args()
make_server(a.data, a.port).serve_forever()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
