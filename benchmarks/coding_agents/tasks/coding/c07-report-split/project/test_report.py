import unittest
from report import summarize

ORDERS = [
    {"id": 1, "customer": "ann", "status": "paid", "items": [{"sku": "a", "qty": 2, "price": 10.0}, {"sku": "b", "qty": 1, "price": 5.0}]},
    {"id": 2, "customer": "bob", "status": "paid", "items": [{"sku": "a", "qty": 10, "price": 15.0}]},
    {"id": 3, "customer": "ann", "status": "cancelled", "items": [{"sku": "z", "qty": 99, "price": 99.0}]},
    {"id": 4, "customer": "cy", "status": "paid", "items": [{"sku": "b", "qty": 5, "price": 5.0}]},
]


class Report(unittest.TestCase):
    def test_full(self):
        self.assertEqual(summarize(ORDERS), {"orders": 3, "cancelled": 1, "total": 185.0, "top_customer": "bob", "best_sku": "a", "avg": 61.67})

    def test_empty(self):
        self.assertEqual(summarize([]), {"orders": 0, "cancelled": 0, "total": 0.0, "top_customer": None, "best_sku": None, "avg": 0.0})


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
