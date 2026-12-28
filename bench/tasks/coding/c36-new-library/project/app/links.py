import random

ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"


class Taken(Exception):
    pass


class Links:
    def __init__(self, db, rnd=None):
        self.db = db
        self.rnd = rnd or random.Random()

    def create(self, url, alias=None):
        if alias:
            try:
                self.db.add("link:" + alias, url)
            except KeyError:
                raise Taken(alias)
            code = alias
        else:
            code = "".join(self.rnd.choice(ALPHABET) for _ in range(6))
            self.db.set("link:" + code, url)
        self.db.set("hits:" + code, 0)
        return code

    def follow(self, code):
        """The address, or None for an unknown code. Counts the visit."""
        try:
            url = self.db.get("link:" + code)
        except KeyError:
            return None
        self.db.incr("hits:" + code, 1)
        return url

    def hits(self, code):
        try:
            return self.db.get("hits:" + code)
        except KeyError:
            return 0

    def codes(self):
        return sorted(k[len("link:"):] for k in self.db.keys("link:"))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
