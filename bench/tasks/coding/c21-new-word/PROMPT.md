We say cart now, not basket. Rename it in the whole project: classes, functions, variables, properties (`state.basket` too), constants, CSS classes, events, the keys of the texts, the address `/basket`, file and folder names, comments, the English texts and the docs. Basket becomes Cart, BASKET_LIMIT becomes CART_LIMIT, basket-line.js becomes cart-line.js, and so on. The German texts say Warenkorb and keep that.

These stay as they are:

- the storage key in src/storage.js: the browsers of our customers hold data under it;
- CHANGELOG.md;
- everything where the word means another thing, such as the wicker baskets and wastebaskets that we sell, and basketball.

`node --test` has to pass at the end; it does not cover everything.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
