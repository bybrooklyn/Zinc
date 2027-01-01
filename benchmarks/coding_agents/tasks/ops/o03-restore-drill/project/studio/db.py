import sqlite3


def connect(data):
    db = sqlite3.connect(f'{data}/app.db', timeout=10)
    db.execute('PRAGMA journal_mode=WAL')
    db.execute('CREATE TABLE IF NOT EXISTS member (id INTEGER PRIMARY KEY, name TEXT, phone BLOB)')
    db.execute('CREATE TABLE IF NOT EXISTS booking (id INTEGER PRIMARY KEY, member INTEGER, wheel INTEGER, day TEXT)')
    return db
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
