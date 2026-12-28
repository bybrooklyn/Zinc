package stock;

import java.math.BigDecimal;

public class Item {
    final Sku sku;
    final String name;
    Integer before;
    Integer now;
    BigDecimal oldPrice;
    BigDecimal price;

    Item(Sku sku, String name, int count, BigDecimal price) {
        this.sku = sku;
        this.name = name;
        this.before = count;
        this.now = count;
        this.oldPrice = price;
        this.price = price;
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
