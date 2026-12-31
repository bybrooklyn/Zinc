from app import dispatch


def f18(n):
    return dispatch.call("get_usr", n % 100)["id"] * 18
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
