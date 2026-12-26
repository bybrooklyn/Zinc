# Runs behind the README's numbers

RTX 3070 Ti 8 GB, Ryzen 9700X, 30 GB of RAM, Linux. The rows of [benchmarks](../../benchmarks.md) point here.

- `2026-12-22-serve.csv`: `zn serve` as shipped, 1.1.2, 0c43c318 and cd2fcb9e (the code of 1.1.3), three runs each by turns, `--ctx 32768`, the MTP head drafting, the table's rows out of RAM before each run. Eight short turns of a chat, four turns of about 5,000 new tokens, and two prompts asked twice. Run 2 of 1.1.2 and of 1.1.3 was slowed by the SSD. The README has the medians of 1.1.3: the chat over turns 2 to 8 of all runs, the prompts over their first asking.
- `2026-12-24-agent.csv`: the server's log of 48 minutes of work with `zinc` on a build between 1.1.3 and `dev`, the DSpine2 drafter loaded: every reply of 10 tokens or more, no text. The mean is all tokens over all the time they took. Contexts are rounded as the log prints them.
- `2026-12-26-serve.csv`: `zn serve` as shipped, v1.1.3 and 04fca48c (the code of 1.2 before its last fixes), three runs each by turns, the same prompts and settings as on 22 December, memory at DDR5-4800 instead of 6000. 1.2 drafts with DSpine2. The README's medians are taken the same way. The second asking of the 5K prompt was read again whole by 04fca48c (2.75 s against 0.97); the fix came after these runs.
