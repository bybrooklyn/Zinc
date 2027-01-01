package stock;

/** An article number. */
public final class Sku implements Comparable<Sku> {
    private final String code;

    public Sku(String code) {
        this.code = code.trim();
    }

    public boolean equals(Sku other) {
        return other != null && code.equalsIgnoreCase(other.code);
    }

    @Override
    public int compareTo(Sku other) {
        return code.compareToIgnoreCase(other.code);
    }

    @Override
    public String toString() {
        return code.toUpperCase();
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
