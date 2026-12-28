# What the foyer screen needs

The screen shows any SVG we put on the stick, scaled to fit, so the root element needs a `viewBox`; everything
outside it is simply not shown.

- One `<rect>` per booking and day, with `data-id` (the booking's id) and `data-day` (`2026-03-10`). A booking that
  runs past midnight has one box on each of the two days. Do not give other rects a `data-id`.
- Each box shows the club's name as a `<text>` that starts inside the box. Long names may be cut short with `…`.
- Seven columns, Monday left, also when a day is empty.
- Time runs downwards at the same scale in every column. Hour labels down the left side, written like `09:00`.
- Draw the hours the week needs; the usual evening programme is between 09:00 and 22:00, but not always.
- Cancelled bookings are not shown.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
