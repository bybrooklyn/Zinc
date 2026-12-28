import secrets

LIFETIME = 30 * 60  # seconds


class Sessions:
    def __init__(self, db):
        self.db = db

    def login(self, user):
        token = secrets.token_hex(8)
        self.db.set("session:" + token, user, ttl=LIFETIME)
        return token

    def who(self, token):
        """The user of a login that is still good, or None."""
        try:
            return self.db.get("session:" + token)
        except KeyError:
            return None

    def logout_all(self, user):
        """Ends every login of the user. Says how many."""
        n = 0
        for key in self.db.keys("session:"):
            if self.db.get(key) == user:
                self.db.delete(key)
                n += 1
        return n
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
