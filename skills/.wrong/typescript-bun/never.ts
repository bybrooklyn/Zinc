// expect: TS2322
type S = { k: "a" } | { k: "b" };
export function f(s: S) { switch (s.k) { case "a": return 1; default: { const n: never = s; return n; } } }
