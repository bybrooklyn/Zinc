from app.users import get_usr


def f32(n):
    return get_usr(n % 100)["id"] + 32
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
