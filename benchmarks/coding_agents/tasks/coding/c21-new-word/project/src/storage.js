import { Basket } from "./basket/index.js";

// The browsers of our customers hold data under this name.
const KEY = "basket";

export function saveBasket(basket, store = globalThis.localStorage) {
  store.setItem(KEY, JSON.stringify(basket.lines));
}

export function loadBasket(store = globalThis.localStorage) {
  return new Basket(JSON.parse(store.getItem(KEY) ?? "[]"));
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
