package stock;

import java.io.IOException;
import java.math.BigDecimal;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Map;

public class Stock {
    private final Map<Sku, Item> items = new HashMap<>();

    public void loadCount(Path file) throws IOException {
        for (String[] r : CsvReader.read(file, 5)) {
            Sku sku = new Sku(r[0]);
            items.put(sku, new Item(sku, r[1].trim(), Integer.parseInt(r[2].trim()), new BigDecimal(r[3].trim())));
        }
    }

    public void deliver(Path file) throws IOException {
        for (String[] r : CsvReader.read(file, 5)) {
            Sku sku = new Sku(r[0]);
            int count = Integer.parseInt(r[2].trim());
            BigDecimal price = new BigDecimal(r[3].trim());
            Item item = items.get(sku);
            if (item == null) {
                item = new Item(sku, r[1].trim(), 0, price);
                items.put(sku, item);
            }
            item.now += count;
            item.price = price;
        }
    }

    public void sell(Path file) throws IOException {
        for (String[] r : CsvReader.read(file, 2)) {
            Sku sku = new Sku(r[0]);
            for (Item item : items.values()) {
                if (item.sku.equals(sku)) {
                    item.now -= Integer.parseInt(r[1].trim());
                    break;
                }
            }
        }
    }

    public Iterable<Item> items() {
        return items.values();
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
