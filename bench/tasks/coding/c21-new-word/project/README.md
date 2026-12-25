# shop

The pages of a small shop, made on the server without any framework. `node --test` runs the tests.

- `src/basket/`: the basket, its lines and its limits. `docs/basket.md` says more.
- `src/pages/`: one file for each page; `render(state, lang)` gives its HTML. `state.basket` is the basket of the visitor.
- `src/storage.js`: keeps the basket in the browser.
- `lang/`: the texts, `styles/`: the looks, `data/products.json`: what we sell.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
