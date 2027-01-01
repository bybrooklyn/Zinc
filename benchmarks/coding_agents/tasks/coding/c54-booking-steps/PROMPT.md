The treasurer says the revenue number is too high again, and last week somebody "finished" a booking that had been cancelled. Both got through without a single complaint from the type checker, which is useless if it lets this happen.

Make the types hold the rules in the README: a step that isn't allowed must not compile, and a booking that is paid must be known to have a payment date and amount (no `?` and no `!` to get at them), a cancelled one a reason. Keep the function names. groupBy and pick in report.ts are used elsewhere too and have any all over them: type them properly while you're there (pick: only keys the object has, and you get only those back).
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
