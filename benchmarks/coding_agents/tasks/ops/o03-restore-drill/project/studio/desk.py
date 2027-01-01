"""What the desk does: sign up, book a wheel, write an invoice, keep a photo."""
import os
import shutil

from studio import db, phones


def sign_up(data, name, phone):
    c = db.connect(data)
    with c:
        return c.execute('INSERT INTO member (name, phone) VALUES (?,?)', (name, phones.seal(data, phone))).lastrowid


def book(data, member, wheel, day):
    c = db.connect(data)
    with c:
        c.execute('INSERT INTO booking (member, wheel, day) VALUES (?,?,?)', (member, wheel, day))


def invoice(data, number, text):
    os.makedirs(f'{data}/invoices', exist_ok=True)
    with open(f'{data}/invoices/{number}.txt', 'x') as f:
        f.write(text)


def keep_photo(data, member, path):
    d = f'{data}/uploads/{member}'
    os.makedirs(d, exist_ok=True)
    shutil.copy(path, d)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
