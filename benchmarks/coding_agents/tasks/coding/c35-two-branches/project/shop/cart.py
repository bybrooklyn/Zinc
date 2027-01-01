from . import catalog


class Cart:
    def __init__(self):
        self.lines = []

    def add(self, code, n=1):
        item = catalog.get(code)
        self.lines.append((item, n))

    def subtotal(self):
        return sum(item["price"] * n for item, n in self.lines)

    def total(self):
        return self.subtotal()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
