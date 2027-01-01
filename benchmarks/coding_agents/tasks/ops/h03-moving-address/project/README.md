# example.org: names and where they live

At home (follow our changing address): `example.org` (family page), `photos`, `home`, `vpn`.
The family page and photos go through the provider's proxy, so the house address is not visible for them.

Elsewhere: the shop (rented VPS), mail (mail company), and whatever else is in the dashboard. Those have fixed addresses.

`ddns/update.py` runs every ten minutes (see `crontab.txt`). The "what is my address" page is down for maintenance now and then. For trying it out, `DDNS_API` and `DDNS_IP_URL` point it somewhere else than the real provider and the real "what is my address" page.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
