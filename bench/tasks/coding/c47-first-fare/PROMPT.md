Our fare service gets restarted every night because its memory and goroutine count only ever go up. Ops also says some requests take far longer than the two
seconds we promise, mostly when a few sellers answer with errors one after another. And the sellers complain we hit them for the same route again and again,
although we have a cache for that. When all of them are down the log shows only one reason, which makes it hard to see who is broken.

Please sort this out in fares (the comments say how it is meant to work). Standard library only. If a signature has to change a little to be correct that is fine,
`NewCache(ttl).Get(ctx, sources, route)` and `First(ctx, sources, route, wait)` must keep working.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
