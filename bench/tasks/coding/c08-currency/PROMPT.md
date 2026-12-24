Add currencies to the app package:

- `fmt(amount, currency="USD")` in app/money.py: USD as now ("$12.34"), EUR with the sign behind and a space ("12.34 €"), GBP "£12.34", JPY "¥1234" (yen have no cents: the amount is in whole yen). Any other code raises ValueError.
- `render(items, currency="USD")` in app/invoice.py uses it in every line, the TOTAL too.
- app/cli.py takes `--currency CODE` anywhere among its arguments.

Everything stays as it is when no currency is given. Add tests for the new parts to test_app.py.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
