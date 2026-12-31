from app import users

COMMANDS = ("get_usr", "get_usr_name")


def call(name, *args):
    if name not in COMMANDS:
        raise ValueError(name)
    return getattr(users, name)(*args)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
