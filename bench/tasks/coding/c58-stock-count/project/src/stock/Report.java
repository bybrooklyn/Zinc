package stock;

import java.math.RoundingMode;
import java.util.Comparator;
import java.util.TreeSet;

public final class Report {
    private Report() {
    }

    private static String money(java.math.BigDecimal value) {
        return value.setScale(2, RoundingMode.HALF_UP).toPlainString();
    }

    public static String of(Stock stock) {
        TreeSet<Item> sorted = new TreeSet<>(Comparator.comparing((Item i) -> i.name));
        for (Item item : stock.items()) {
            sorted.add(item);
        }
        StringBuilder out = new StringBuilder("STOCK\n");
        for (Item i : sorted) {
            out.append(i.sku).append(';').append(i.name).append(';').append(i.now).append(';').append(money(i.price)).append('\n');
        }
        out.append("PRICE CHANGES\n");
        for (Item i : sorted) {
            if (!i.price.equals(i.oldPrice)) {
                out.append(i.sku).append(';').append(money(i.oldPrice)).append(';').append(money(i.price)).append('\n');
            }
        }
        out.append("NOT MOVED\n");
        for (Item i : sorted) {
            if (i.now == i.before) {
                out.append(i.sku).append('\n');
            }
        }
        return out.toString();
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
