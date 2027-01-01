The board in the workshop is wrong: finished jobs never leave it and the missing parts show "undefined". The type checker said nothing about any of it, because bus.ts takes any string and any data.

Please type the bus so that this kind of mistake cannot compile any more: the name of the event and what it carries have to match the list (events.ts), in on, once and emit. An event that carries nothing is emitted with the name alone. Then fix what turns up. The bus is also going to be used with other lists of events, so don't tie it to ours.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
