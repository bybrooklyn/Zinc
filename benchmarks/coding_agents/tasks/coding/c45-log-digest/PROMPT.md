digest hangs. I ran it on last night's logs and after twenty minutes it still had not printed anything, so I killed it. It's supposed to use 4 threads but top
showed one core busy the whole time, which I thought was odd. Before it started hanging I once had a total that did not match the per-file numbers.

Can you make `digest()` do what its doc comment says? std only please, the build machine has no crates.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
