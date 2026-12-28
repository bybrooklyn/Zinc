import { lateFee } from "./fees";
import { send } from "./notify";

export interface Loan {
  title: string;
  who: string;
  due: string;
}

/** Writes to everybody who owes something today and says how many that were. */
export function remind(loans: Loan[], today: Date = new Date()): number {
  let n = 0;
  for (const loan of loans) {
    const fee = lateFee(loan.due, today);
    if (fee === 0) continue;
    send(loan.who, `"${loan.title}" is late. You owe ${(fee / 100).toFixed(2)}.`);
    n++;
  }
  return n;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
