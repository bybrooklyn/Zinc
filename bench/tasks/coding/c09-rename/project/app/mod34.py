from app import dispatch


def f34(n):
    return dispatch.call("get_usr", n % 100)["id"] * 34
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
