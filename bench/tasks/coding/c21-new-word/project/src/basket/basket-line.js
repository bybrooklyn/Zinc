import { MAX_PER_BASKET_LINE } from "./basket-limits.js";

/** One line of a basket: a product and how many of it. */
export class BasketLine {
  constructor(product, count) {
    this.product = product;
    this.count = Math.min(count, MAX_PER_BASKET_LINE);
  }

  get price() {
    return this.product.price * this.count;
  }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
