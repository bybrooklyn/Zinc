from app.legacy.api import V1, get_usr as v1_get


def f23(n):
    return V1["get_usr"](n % 100)["id"] + v1_get(23)["id"]
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
