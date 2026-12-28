package stock;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

public final class StockTest {
    public static void main(String[] args) throws IOException {
        Path count = Files.createTempFile("count", ".csv");
        Path sold = Files.createTempFile("sold", ".csv");
        Files.writeString(count, "sku;name;quantity;price;note\nAA-1;Hammer;4;9.50;x\n");
        Files.writeString(sold, "sku;quantity\nAA-1;1\n");
        Stock stock = new Stock();
        stock.loadCount(count);
        stock.sell(sold);
        String report = Report.of(stock);
        assert report.contains("AA-1;Hammer;3;9.50") : report;
        System.out.println("ok");
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
