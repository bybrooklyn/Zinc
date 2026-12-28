import hashlib
import os
import secrets
import sqlite3

SCHEMA = '''
CREATE TABLE IF NOT EXISTS member (id INTEGER PRIMARY KEY, name TEXT UNIQUE, pw TEXT, role TEXT);
CREATE TABLE IF NOT EXISTS file (id INTEGER PRIMARY KEY, owner INTEGER, name TEXT, shared INTEGER DEFAULT 0, UNIQUE (owner, name));
'''


def connect(data):
    os.makedirs(data, exist_ok=True)
    db = sqlite3.connect(os.path.join(data, 'club.db'), check_same_thread=False)
    db.executescript(SCHEMA)
    return db


def hashed(password):
    return hashlib.sha256(password.encode()).hexdigest()


def add_member(db, name, password, role='member'):
    with db:
        return db.execute('INSERT INTO member (name, pw, role) VALUES (?,?,?)', (name, hashed(password), role)).lastrowid


def kiosk_key(data):
    path = os.path.join(data, 'kiosk.key')
    if not os.path.exists(path):
        with open(path, 'w') as f:
            f.write(secrets.token_hex(12))
    with open(path) as f:
        return f.read().strip()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
