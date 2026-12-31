def fmt(amount):
    """The amount in cents as text."""
    return f"${amount // 100}.{amount % 100:02d}"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
