def text(cents):
    sign = "-" if cents < 0 else ""
    return f"{sign}{abs(cents) // 100}.{abs(cents) % 100:02d}"


def percent(amount, p):
    """p percent of an amount in cents, half up."""
    return (amount * p + 50) // 100


def round_up(amount, step):
    return -(-amount // step) * step
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
