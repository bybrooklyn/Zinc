"""The public v1 API. Its names are fixed: customers call them."""
from app import users


def get_usr(uid):
    return users.get_usr(uid)


V1 = {"get_usr": get_usr}
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
