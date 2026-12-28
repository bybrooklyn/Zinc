def money(cents):
    return f"{cents // 100}.{cents % 100:02d}"


def render(cart):
    out = []
    for item, n in cart.lines:
        out.append(f"{n} x {item['name']:<10}{money(item['price'] * n):>8}")
    out.append(f"{'TOTAL':<14}{money(cart.total()):>8}")
    return "\n".join(out)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
