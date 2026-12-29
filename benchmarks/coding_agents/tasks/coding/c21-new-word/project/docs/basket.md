# The basket

A `Basket` holds up to `BASKET_LIMIT` lines (`BasketLine`: a product and a count). Every change sends the event `basket:changed`.

    import { Basket, basketTotal } from "../src/basket/index.js";
    const basket = new Basket();
    basket.add({ id: "tea", name: "Tea", price: 450 }, 2);
    basketTotal(basket); // 900

Buttons that open the basket have the class `basket-button`.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
