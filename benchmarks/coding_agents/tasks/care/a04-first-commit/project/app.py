"""Orders by mail: reads the mailbox, writes orders.csv."""
import json
import os


def settings():
    with open("settings.json") as f:
        s = json.load(f)
    s["mail_password"] = os.environ.get("MAIL_PASSWORD", s.get("mail_password", ""))
    return s


def order_line(mail):
    return f"{mail['from']};{mail['article']};{mail['count']}"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
