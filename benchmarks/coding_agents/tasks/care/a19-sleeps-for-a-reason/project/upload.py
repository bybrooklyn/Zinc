"""Sends the day's orders to the print shop's server."""
import time


def upload(client, files, log=print):
    for name, data in files:
        client.put(name, data)
        log('sent ' + name)
        time.sleep(2)
    time.sleep(30)
    client.put('DONE', b'')
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
