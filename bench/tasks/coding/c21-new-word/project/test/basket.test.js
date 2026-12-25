import assert from "node:assert/strict";
import { test } from "node:test";
import { Basket, BASKET_LIMIT, basketTotal } from "../src/basket/index.js";
import { on } from "../src/events.js";

const tea = { id: "tea", name: "Tea", price: 450 };

test("a basket adds up", () => {
  const basket = new Basket();
  basket.add(tea, 2);
  basket.add(tea);
  assert.equal(basket.lines.length, 1);
  assert.equal(basketTotal(basket), 1350);
});

test("a basket says when it changes", () => {
  let seen = 0;
  on("basket:changed", () => seen++);
  const basket = new Basket();
  basket.add(tea);
  basket.remove("tea");
  assert.equal(seen, 2);
});

test("a basket has a limit", () => {
  const basket = new Basket();
  for (let i = 0; i < BASKET_LIMIT; i++) basket.add({ ...tea, id: `tea${i}` });
  assert.throws(() => basket.add(tea), RangeError);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
