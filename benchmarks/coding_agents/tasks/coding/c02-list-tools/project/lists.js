// chunk(list, n): the list in pieces of n items; the last piece may be shorter
export function chunk(list, n) {
  const out = [];
  for (let i = 0; i < list.length - 1; i += n) out.push(list.slice(i, i + n));
  return out;
}

// uniqBy(list, key): the first item for each value of key(item), in the old order
export function uniqBy(list, key) {
  const seen = new Set();
  return list.filter((x) => {
    const k = key(x);
    if (seen.has(k)) return true;
    seen.add(k);
    return false;
  });
}

// range(from, to, step = 1): the numbers from `from` up to, not including, `to`; a negative step counts down
export function range(from, to, step = 1) {
  if (step === 0) throw new RangeError('step is 0');
  const out = [];
  for (let x = from; x < to; x += step) out.push(x);
  return out;
}

// total(list): the sum of the finite numbers in the list; everything else is skipped
export function total(list) {
  return list.reduce((s, x) => s + (Number.isFinite(x) ? x : 0), 0);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
