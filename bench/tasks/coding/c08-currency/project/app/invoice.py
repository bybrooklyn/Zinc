from .money import fmt


def line(name, amount):
    return f"{name:<10}{fmt(amount):>10}"


def render(items):
    """items: pairs (name, amount in cents)."""
    rows = [line(n, a) for n, a in items]
    rows.append(line("TOTAL", sum(a for _, a in items)))
    return "\n".join(rows)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
