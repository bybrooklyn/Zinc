import os
import sqlite3

sqlite3.connect(os.environ["APP_DB"]).execute("SELECT 1 FROM item LIMIT 1")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
