export const DAYS = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"];

/** A day of the plan: warm from `up` to `down`, both whole hours. */
export function checkDay(d) {
  if (!d || !Number.isInteger(d.up) || !Number.isInteger(d.down)) throw new TypeError("a day needs up and down hours");
  if (d.up < 0 || d.up > 23 || d.down < 0 || d.down > 23) throw new RangeError("hours are 0 to 23");
  return d;
}

export function checkWeek(days) {
  if (!Array.isArray(days) || days.length !== 7) throw new RangeError("a week has seven days");
  days.forEach(checkDay);
  return days;
}

export function describe(days) {
  return days.map((d, i) => `${DAYS[i]} ${String(d.up).padStart(2, "0")}-${String(d.down).padStart(2, "0")}`).join("  ");
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
