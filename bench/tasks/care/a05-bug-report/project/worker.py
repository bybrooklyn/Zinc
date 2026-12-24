"""Takes parcels from the queue and prints labels."""
import configparser

from lib.minique import Queue

c = configparser.ConfigParser(interpolation=None)
c.read("worker.ini")
q = Queue(c["queue"]["url"], visible=c["queue"]["visible"], batch=c.getint("queue", "batch"), retry=c.getint("queue", "retry"))
for job in q.take():
    print("label for", job)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
