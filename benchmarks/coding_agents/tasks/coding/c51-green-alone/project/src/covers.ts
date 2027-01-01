const seen = new Map<string, string>();

/** The address of a book's cover picture, asked once for each ISBN. */
export async function coverUrl(base: string, isbn: string): Promise<string | null> {
  const known = seen.get(isbn);
  if (known) return known;
  const r = await fetch(`${base}/cover/${isbn}`);
  if (!r.ok) return null;
  const { url } = (await r.json()) as { url: string };
  seen.set(isbn, url);
  return url;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
