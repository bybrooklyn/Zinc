"""The club's member store. Several programs write to members.db all day."""
import sqlite3


def connect(path):
    con = sqlite3.connect(path, timeout=5)
    con.execute('PRAGMA journal_mode=WAL')
    return con


def add(con, name, email, joined):
    with con:
        con.execute('INSERT INTO members (name, email, joined) VALUES (?, ?, ?)', (name, email, joined))


def change_email(con, member_id, email):
    with con:
        con.execute('UPDATE members SET email = ? WHERE id = ?', (email, member_id))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
