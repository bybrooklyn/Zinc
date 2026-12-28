# The new shape of shop.db

We outgrew two things: several addresses crammed into one field, and money kept as a float.

`python3 migrate.py [DB]` (DB is shop.db when none is named) changes the file in place:

- new table `customer_emails(customer_id INTEGER, email TEXT, is_main INTEGER)`: one row for each address.
  `customers.email` held one address, several separated by `;` or `,`, an empty text or nothing.
  Spaces are cut off, a customer's repeated address is stored once, the first one is the main one (is_main 1, the others 0).
- `customers` loses the column `email`.
- `orders.total` (euros) becomes `orders.total_cents INTEGER`; no amount stays no amount.
- Nobody and nothing gets lost: every customer and every order is still there with its id, whatever state it is in.
- Running it again on a file that is already in the new shape does nothing and succeeds.
- Before it changes anything it copies the file to `DB.bak`; it does not overwrite an existing one.

`report.py` has to print the same as before.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
