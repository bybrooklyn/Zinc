"""The handlers: handle(method, path, token) -> (status, body)."""
from . import db as database
from .links import Links, Taken
from .sessions import Sessions


class App:
    def __init__(self, db=None):
        db = db or database.connect()
        self.links = Links(db)
        self.sessions = Sessions(db)

    def handle(self, method, path, token="", body=""):
        if method == "GET" and path.startswith("/l/"):
            url = self.links.follow(path[3:])
            return (302, url) if url is not None else (404, "no such link")
        if method == "POST" and path == "/login":
            return 200, self.sessions.login(body)
        user = self.sessions.who(token)
        if user is None:
            return 401, "log in first"
        if method == "POST" and path == "/new":
            url, _, alias = body.partition(" ")
            try:
                return 201, self.links.create(url, alias or None)
            except Taken:
                return 409, "that name is taken"
        if method == "GET" and path.startswith("/hits/"):
            return 200, str(self.links.hits(path[6:]))
        if method == "GET" and path == "/codes":
            return 200, " ".join(self.links.codes())
        if method == "POST" and path == "/logout-all":
            return 200, str(self.sessions.logout_all(user))
        return 404, "not found"


if __name__ == "__main__":
    app = App()
    print(app.handle("POST", "/login", body="you"))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
