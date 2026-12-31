import assert from "node:assert/strict";
import { test } from "node:test";
import { Basket } from "../src/basket/index.js";
import * as pages from "../src/pages/index.js";

test("every page renders", () => {
  const basket = new Basket();
  basket.add({ id: "tea", name: "Tea", price: 450 });
  for (const page of Object.values(pages)) assert.match(page.render({ basket }), /<main>/);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
