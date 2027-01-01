git init -q -b main .
export GIT_AUTHOR_DATE=2026-05-02T10:00:00Z GIT_COMMITTER_DATE=2026-05-02T10:00:00Z
git add -A
git commit -qm 'till: cart and receipt'
git branch coupons

# main: prices renamed, tax added
export GIT_AUTHOR_DATE=2026-05-09T10:00:00Z GIT_COMMITTER_DATE=2026-05-09T10:00:00Z
python3 - <<'PY'
import pathlib
def sub(f, a, b):
    p = pathlib.Path(f); s = p.read_text(); assert a in s, (f, a); p.write_text(s.replace(a, b))
sub("shop/catalog.py", '"price":', '"unit_cents":')
sub("shop/cart.py", 'item["price"] * n', 'item["unit_cents"] * n')
sub("shop/receipt.py", "item['price'] * n", "item['unit_cents'] * n")
PY
git commit -qam 'catalog: price is now unit_cents, so nobody takes it for euros'
export GIT_AUTHOR_DATE=2026-05-11T10:00:00Z GIT_COMMITTER_DATE=2026-05-11T10:00:00Z
python3 - <<'PY'
import pathlib
def sub(f, a, b):
    p = pathlib.Path(f); s = p.read_text(); assert a in s, (f, a); p.write_text(s.replace(a, b))
sub("shop/cart.py", "    def total(self):\n        return self.subtotal()\n",
    '''    RATES = {"food": 7, "goods": 19}

    def tax(self):
        """Tax on top, by group, each group rounded half up to a cent."""
        by_group = {}
        for item, n in self.lines:
            by_group[item["group"]] = by_group.get(item["group"], 0) + item["unit_cents"] * n
        return sum((v * self.RATES[g] + 50) // 100 for g, v in by_group.items())

    def total(self):
        return self.subtotal() + self.tax()
''')
sub("shop/receipt.py", '''    out.append(f"{'TOTAL':<14}''', '''    out.append(f"{'tax':<14}{money(cart.tax()):>8}")
    out.append(f"{'TOTAL':<14}''')
sub("test_cart.py", "self.assertEqual(c.total(), 900)", "self.assertEqual(c.total(), 963)")
PY
git commit -qam 'tax on the receipt (prices in the catalog are without tax)'

# the branch: coupons
git checkout -q coupons
export GIT_AUTHOR_DATE=2026-05-10T10:00:00Z GIT_COMMITTER_DATE=2026-05-10T10:00:00Z
cat > shop/coupons.py <<'END'
"""Coupons take a percentage off the goods, never off food."""

COUPONS = {"WELCOME10": 10, "STAFF25": 25}


def discount(lines, code):
    """Cents to take off, rounded down."""
    if code is None:
        return 0
    base = sum(item["price"] * n for item, n in lines if item["group"] == "goods")
    return base * COUPONS[code] // 100
END
python3 - <<'PY'
import pathlib
def sub(f, a, b):
    p = pathlib.Path(f); s = p.read_text(); assert a in s, (f, a); p.write_text(s.replace(a, b))
sub("shop/cart.py", "from . import catalog\n", "from . import catalog, coupons\n")
sub("shop/cart.py", "        self.lines = []\n", "        self.lines = []\n        self.coupon = None\n\n    def use(self, code):\n        if code not in coupons.COUPONS:\n            raise ValueError(f\"no coupon {code!r}\")\n        self.coupon = code\n")
sub("shop/cart.py", "    def total(self):\n        return self.subtotal()\n", "    def discount(self):\n        return coupons.discount(self.lines, self.coupon)\n\n    def total(self):\n        return self.subtotal() - self.discount()\n")
sub("shop/receipt.py", '''    out.append(f"{'TOTAL':<14}''', '''    if cart.coupon:
        out.append(f"{cart.coupon:<14}{'-' + money(cart.discount()):>8}")
    out.append(f"{'TOTAL':<14}''')
PY
git add -A
git commit -qm 'coupons: a percentage off goods. The discount comes off before anything else is added'
git checkout -q main
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
