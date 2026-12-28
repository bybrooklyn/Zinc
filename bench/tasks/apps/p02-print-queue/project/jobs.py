import json


class Job:
    def __init__(self, number, name, owner, pages, state):
        self.number, self.name, self.owner, self.pages, self.state = number, name, owner, pages, state


def load(path):
    with open(path, encoding="utf-8") as f:
        return [Job(j["id"], j["name"], j["owner"], j["pages"], j.get("state", "queued")) for j in json.load(f)]


def plain(jobs):
    return "".join(f"{j.number}\t{j.name}\t{j.owner}\t{j.pages}\t{j.state}\n" for j in jobs)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
