import { RATE, type Booking } from "./model.ts";

export function request(id: string, room: string, hours: number): Booking {
  return { id, room, hours, state: "requested" };
}

export function pay(b: Booking, when: string): Booking {
  return { ...b, state: "paid", paidAt: when, amount: (RATE[b.room] ?? 0) * b.hours };
}

export function cancel(b: Booking, reason: string): Booking {
  return { ...b, state: "cancelled", reason };
}

export function finish(b: Booking): Booking {
  return { ...b, state: "done" };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
