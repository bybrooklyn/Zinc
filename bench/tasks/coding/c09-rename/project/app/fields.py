"""One field of a user, by its name: field(3, "name")."""
from app import users


def field(uid, what=""):
    f = getattr(users, "get_usr" + ("_" + what if what else ""), None)
    if f is None:
        raise ValueError(what)
    return f(uid)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
