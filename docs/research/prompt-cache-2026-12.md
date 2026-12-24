# Five minutes or an hour in Anthropic's cache

24 December 2026. A simulation, not a bill.

Anthropic keeps what it has read of a chat for five minutes after the last request, or for an
hour when it is asked to. Writing for an hour costs 2 times the input price, for five minutes 1.25
times. Reading from the cache costs 0.05 times on Claude Opus 5.6
([its document](https://platform.claude.com/docs/en/build-with-claude/prompt-caching)).

**What went in.** The times and token counts of two long coding sessions with another harness, and
no text of them. A person wrote 634 messages in them. The pause before a message was under five
minutes for 84%, between five minutes and an hour for 13%, longer for 3%; the middle one was 53
seconds. The sessions were cut into chats of 5, 12 and 25 messages, each counted as a new chat
that starts at 12K tokens and grows as the real one did.

**Input cost of the middle chat of each size**, Claude Opus 5.6 at $4 a million tokens:

| Chat | Requests | Ends at | Five minutes | An hour | The hour after the first long pause |
|---|---|---|---|---|---|
| 5 messages | 51 | 94K tokens | $1.17 | $1.39 | $1.23 |
| 12 messages | 120 | 197K tokens | $5.44 | $4.94 | $5.19 |
| 25 messages | 254 | 438K tokens | $26.85 | $15.30 | $15.37 |

The hour from the start was cheaper than five minutes in 50% of the 125 short chats, 73% of the 52
middle ones and 88% of the 25 long ones.

So the hour costs a little more in a short chat and nearly half less in a long one. The last column
is the way between them: a chat begins with five minutes and changes to the hour at the first pause
that outlasts them. All of it has to be written again then anyway, and from there on for an hour.
That is what Zinc does in a chat with somebody at it. Subagents and `-p` stay with five
minutes: nobody thinks between their steps.

**What this does not show.** Two sessions of one person, long working days with many subagents.
Their pauses are measured from the start of the last request, not from the end of its answer, as
the cache's own time is. A compaction counts as no growth, and a request never adds more than 40K
tokens. Nothing was measured at the real API.

**A third way, not built.** A request without an answer every 280 seconds keeps the five-minute
cache alive while the user thinks. With six at most it came to $1.08, $4.29 and $14.22, the least in
all three sizes. On average the hour was cheaper, because a few long pauses weigh much. It would
spend money while nobody is there.
