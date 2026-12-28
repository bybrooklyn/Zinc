package stock;

import java.io.IOException;
import java.nio.file.Path;

public final class Main {
    private Main() {
    }

    public static void main(String[] args) throws IOException {
        if (args.length < 2) {
            System.err.println("usage: stock.Main STOCK SOLD [DELIVERY...]");
            System.exit(2);
        }
        Stock stock = new Stock();
        stock.loadCount(Path.of(args[0]));
        for (int i = 2; i < args.length; i++) {
            stock.deliver(Path.of(args[i]));
        }
        stock.sell(Path.of(args[1]));
        System.out.print(Report.of(stock));
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
