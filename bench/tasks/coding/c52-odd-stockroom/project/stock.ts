import { Database } from "bun:sqlite";

export interface Item {
  sku: string;
  name: string;
  qty: number;
  cents: number;
  /** the 18 digit number on the pallet label, "" when it is loose stock */
  pallet: string;
}

export function open(path: string): Database {
  const db = new Database(path, { create: true });
  db.run("PRAGMA journal_mode = WAL");
  db.run("CREATE TABLE IF NOT EXISTS items (sku TEXT PRIMARY KEY, name TEXT, qty INTEGER, cents INTEGER, pallet INTEGER)");
  return db;
}

const COLUMNS = "sku, name, qty, cents, ifnull(pallet, '') AS pallet";

function asItem(row: any): Item {
  return { ...row, pallet: String(row.pallet) };
}

export function add(db: Database, item: Item): void {
  db.query("INSERT INTO items (sku, name, qty, cents, pallet) VALUES ($sku, $name, $qty, $cents, nullif($pallet, ''))").run(item as any);
}

export function find(db: Database, sku: string): Item | undefined {
  const row = db.query(`SELECT ${COLUMNS} FROM items WHERE sku = ?`).get(sku);
  if (row === undefined) return undefined;
  return row && asItem(row);
}

/** Takes n pieces out; returns what is left. */
export function take(db: Database, sku: string, n: number): number {
  const row = db.query("SELECT qty FROM items WHERE sku = ?").get(sku) as { qty: number } | undefined;
  if (row === undefined) throw new Error("unknown article: " + sku);
  if (n > row.qty) throw new Error("not enough of " + sku);
  db.query("UPDATE items SET qty = qty - ? WHERE sku = ?").run(n, sku);
  return row.qty - n;
}

async function check(line: { sku: string; qty: number }) {
  // the supplier's list is checked line by line
  if (!Number.isInteger(line.qty) || line.qty <= 0) throw new Error("bad quantity for " + line.sku);
}

/** A delivery: every line is booked, or none when one line is wrong. */
export async function receive(db: Database, lines: { sku: string; qty: number }[]): Promise<void> {
  const book = db.transaction(async (all: { sku: string; qty: number }[]) => {
    for (const line of all) {
      await check(line);
      const r = db.query("UPDATE items SET qty = qty + ? WHERE sku = ?").run(line.qty, line.sku);
      if (r.changes === 0) throw new Error("unknown article: " + line.sku);
    }
  });
  await book(lines);
}

export function search(db: Database, text: string): Item[] {
  return db.query(`SELECT ${COLUMNS} FROM items WHERE name LIKE '%${text}%' ORDER BY name`).all().map(asItem);
}

/** What the stock is worth, in cents. */
export function value(db: Database): number {
  const row = db.query("SELECT sum(qty * cents) AS v FROM items").get() as { v: number };
  return row.v;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
