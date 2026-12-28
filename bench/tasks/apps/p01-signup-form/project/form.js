import { STEPS, PRIVATE, empty, check } from "./steps.js";

const KEY = "signup-draft";

export function makeForm({ storage, send, show = () => {} }) {
  let step = 0;
  let values = empty();
  let typed = {};          // what is on the screen but not yet accepted
  let errors = {};
  let status = "editing";

  // bring back a draft
  const saved = storage.getItem(KEY);
  if (saved) {
    try {
      const d = JSON.parse(saved);
      for (const [k, v] of Object.entries(d.values)) {
        if (!(k in values)) continue;
        if (k === "days") values.days = v ? [v] : [];
        else if (k === "lift") values.lift = Boolean(v);
        else values[k] = v;
      }
      step = d.step || 0;
    } catch {
      storage.removeItem(KEY);
    }
  }

  function state() {
    return { step, values: { ...values, ...typed }, errors: { ...errors }, status };
  }

  function save() {
    const keep = {};
    for (const [k, v] of Object.entries(values)) {
      if (!PRIVATE.includes(k)) keep[k] = String(v);
    }
    storage.setItem(KEY, JSON.stringify({ step, values: keep }));
  }

  function changed() {
    show(state());
  }

  function input(name, value) {
    typed[name] = value;
    if (status !== "sending") status = "editing";
  }

  function next() {
    const all = { ...values, ...typed };
    errors = check(step, all);
    if (Object.keys(errors).length) {
      typed = {};
      changed();
      return false;
    }
    values = all;
    typed = {};
    if (step < STEPS.length - 1) step += 1;
    save();
    changed();
    return true;
  }

  function back() {
    typed = {};
    errors = {};
    if (step > 0) step -= 1;
    changed();
  }

  async function submit() {
    const all = { ...values, ...typed };
    errors = check(step, all);
    if (Object.keys(errors).length) {
      typed = {};
      changed();
      return false;
    }
    status = "sending";
    changed();
    try {
      await send(all);
      status = "sent";
    } catch {
      status = "failed";
    }
    // start fresh for the next person
    values = empty();
    typed = {};
    step = 0;
    storage.removeItem(KEY);
    changed();
    return status === "sent";
  }

  return { state, input, next, back, submit };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
