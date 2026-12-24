from app import users


def f1(n):
    u = users.get_usr(n % 100)
    return len(u["name"]) + 1
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
