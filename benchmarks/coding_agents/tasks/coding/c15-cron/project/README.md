# cronkit

`next(expr, from)` returns the first time strictly after `from` (a Date) that matches `expr`, as a Date. Everything is in UTC.

`expr` has five fields with spaces between them: minute (0-59), hour (0-23), day of the month (1-31), month (1-12), weekday (0-6, 0 is Sunday; 7 is Sunday too, also at the end of a range: `5-7` is Friday to Sunday).

A field is a list of items with commas between them. An item is `*`, a number, a range `a-b`, or `*` or a range with `/n` behind it: every n-th value, counted from the start of the range.

- Names of months and weekdays work in any case: `JAN` to `DEC`, `SUN` to `SAT`, in ranges too.
- When both the day of the month and the weekday are restricted (neither field is `*`), a day matches when either of them matches.
- Seconds and milliseconds of the result are 0.
- A value that is out of range, a range that runs backwards, a step of 0, an empty item or anything unreadable throws a RangeError whose message names the field: "minute", "hour", "day", "month" or "weekday". A wrong number of fields throws a RangeError with "fields" in it.
- When nothing matches within 8 years (`0 0 30 2 *`), the result is null.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
