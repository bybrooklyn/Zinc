# club billing

Every night `python3 -m app` charges the members whose `next_due` has come.

- A member is billed once a month on their `billing_day`; in months that are too short, on the last day.
- The payment service takes a `key` with each charge. A second charge with a key it has seen does nothing
  and returns the first one's number. It can time out after the money has moved.
- A declined card or a timeout is tried again the next night.

logs/ and data/statement.csv (from the payment service) are records: they are not edited.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
