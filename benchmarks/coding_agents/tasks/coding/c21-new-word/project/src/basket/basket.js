import { emit } from "../events.js";
import { BASKET_LIMIT } from "./basket-limits.js";
import { BasketLine } from "./basket-line.js";

/** What a visitor wants to buy. */
export class Basket {
  constructor(lines = []) {
    this.lines = lines.map((l) => new BasketLine(l.product, l.count));
  }

  add(product, count = 1) {
    const line = this.lines.find((l) => l.product.id === product.id);
    if (!line && this.lines.length === BASKET_LIMIT) throw new RangeError("The basket is full");
    if (line) line.count += count;
    else this.lines.push(new BasketLine(product, count));
    emit("basket:changed", this);
  }

  remove(id) {
    this.lines = this.lines.filter((l) => l.product.id !== id);
    emit("basket:changed", this);
  }
}

export function basketTotal(basket) {
  return basket.lines.reduce((sum, l) => sum + l.price, 0);
}

export const basketIsEmpty = (basket) => basket.lines.length === 0;
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
