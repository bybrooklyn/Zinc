from app import users


def f13(n):
    u = users.get_usr(n % 100)
    return len(u["name"]) + 13
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
