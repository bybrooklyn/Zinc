STEPS = [(30, 8), (20, 5), (10, 2)]


def percent(qty):
    for at_least, value in STEPS:
        if qty >= at_least:
            return value
    return 0
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
