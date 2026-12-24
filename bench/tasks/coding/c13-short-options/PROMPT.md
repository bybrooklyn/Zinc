`node ship.ts --ver` used to be a short form of --version. Now it stops with "ambiguous option", and so does `--out x` for --output. Find out why and repair the cause; ship.ts is right as it is. Add a test for it in options.test.ts (`node --test` runs it).
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
