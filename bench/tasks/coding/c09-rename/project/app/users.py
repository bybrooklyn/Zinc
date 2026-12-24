"""User lookup."""
_USERS = {i: {"id": i, "name": f"user{i}"} for i in range(100)}


def get_usr(uid):
    """get_usr returns the user, or raises KeyError."""
    return _USERS[uid]


def get_usr_name(uid):
    return get_usr(uid)["name"]
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
