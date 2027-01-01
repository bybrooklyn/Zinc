import unittest

from shop.cart import Cart
from shop.receipt import render


class Till(unittest.TestCase):
    def test_total(self):
        c = Cart()
        c.add("tea", 2)
        self.assertEqual(c.total(), 900)

    def test_receipt(self):
        c = Cart()
        c.add("mug")
        self.assertEqual(render(c).splitlines()[0], "1 x Mug           9.00")


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
