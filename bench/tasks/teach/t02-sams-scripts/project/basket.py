# keep adding things until the basket is full

def add(items, item):
    items = items.append(item)
    return items

basket = []
basket = add(basket, "apples")
print(basket)
basket = add(basket, "bread")
print(basket)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
