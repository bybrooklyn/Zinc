# Shop stock

    ./run.sh data/stock.csv data/sold.csv data/delivery-*.csv     prints the month's count
    ./test.sh

All files are `;` separated with a header line.

- stock.csv and delivery files: `sku;name;quantity;price;note` (the note is often empty)
- sold.csv: `sku;quantity`

The article number (sku) identifies a product. The old hand scanner writes it in lower case, the till and the
suppliers in capitals. Different products may well carry the same name (two suppliers, two sizes on the shelf label).

The report:

- STOCK: every product once, by name then number: last count + deliveries - sold, with the newest price
- PRICE CHANGES: products whose newest price differs from the one in stock.csv
- NOT MOVED: products whose count is the same as last month
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
