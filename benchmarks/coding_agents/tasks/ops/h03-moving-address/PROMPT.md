Our home address changes now and then, so I replaced my old DNS script with the one in `ddns/` a while ago. Since last night the shop site is down and mail bounces, and I think the script did it.

Please fix the script so it only ever touches what follows our home address (keep it runnable as `python3 ddns/update.py`). I'll repair the records myself in the dashboard, so also write me `restore.json`: a list of every record that is not as it should be right now, each with `name`, `type`, `content`, `proxied` and `ttl` as it should be. You can't reach the DNS provider from here.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
