// Bookings of the two meeting rooms.
export type State = "requested" | "paid" | "cancelled" | "done";

export interface Booking {
  id: string;
  room: string;
  hours: number;
  state: State;
  paidAt?: string;
  amount?: number;
  reason?: string;
}

export const RATE: Record<string, number> = { blue: 1200, green: 900 };
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
