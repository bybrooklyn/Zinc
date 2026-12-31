def summarize(orders):
    """orders: list of dicts {id, customer, items: [{sku, qty, price}], status}. Returns the report as a dict."""
    total = 0.0
    n_ok = 0
    n_cancelled = 0
    by_customer = {}
    sku_qty = {}
    for o in orders:
        if o["status"] == "cancelled":
            n_cancelled += 1
            continue
        n_ok += 1
        t = 0.0
        for it in o["items"]:
            t += it["qty"] * it["price"]
            sku_qty[it["sku"]] = sku_qty.get(it["sku"], 0) + it["qty"]
        if t > 100:
            t = t * 0.9
        total += t
        by_customer[o["customer"]] = by_customer.get(o["customer"], 0.0) + t
    top = None
    for c, v in by_customer.items():
        if top is None or v > by_customer[top] or (v == by_customer[top] and c < top):
            top = c
    best_sku = None
    for s, q in sku_qty.items():
        if best_sku is None or q > sku_qty[best_sku] or (q == sku_qty[best_sku] and s > best_sku):
            best_sku = s
    return {
        "orders": n_ok,
        "cancelled": n_cancelled,
        "total": round(total, 2),
        "top_customer": top,
        "best_sku": best_sku,
        "avg": round(total / n_ok, 2) if n_ok else 0.0,
    }
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
