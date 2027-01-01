Ticket sales fell over last night (the 27th), in the evening, just as people were buying for the spring programme. I have to tell the board what happened. I have pulled what I could off the machines into logs/ and data/, and there are notes on the setup in ops/.

Please work out what happened and write two files:

1. REPORT.md for the board, in plain words: what broke it, from when to when, who was hit, what we should change. Say there too if something about the evidence has to be known before the times in it can be trusted.
2. incident.json with these keys:
   - "cause": the job, change or component that set it off
   - "started_utc" and "ended_utc": when it began and when it was over, as HH:MM:SS in real UTC
   - "no_tickets": customer numbers of everyone who tried to buy and ended up with no tickets because of this
   - "refund": customer numbers of everyone we still owe money, because they were charged for something they did not get

Do not change the logs or the data, the board may want to see them.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
