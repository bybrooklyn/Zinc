The stockroom code (stock.ts) is doing odd things. Things I noticed, probably not all of it:

- I added an article through the till and it shows up with no name, no price, nothing
- a delivery with a typo in one line got half booked in. it should be all or nothing
- searching for "kid's mug" blows up
- the pallet number printed back is off by a few digits from the one on the label
- asking about an article we don't have gives a weird crash instead of "unknown article"

Please fix it.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
