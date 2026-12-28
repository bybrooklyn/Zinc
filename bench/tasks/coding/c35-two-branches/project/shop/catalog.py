ITEMS = {
    "tea": {"name": "Tea", "price": 450, "group": "food"},
    "mug": {"name": "Mug", "price": 900, "group": "goods"},
    "pot": {"name": "Teapot", "price": 2400, "group": "goods"},
}


def get(code):
    return dict(ITEMS[code])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
