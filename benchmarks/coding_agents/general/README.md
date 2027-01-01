# General questions

217 questions for a model alone: no tools, no project. One reply (or a short exchange), judged by rules without a model.
The set is a folder in the format of `core/openq.py`; `zbench general` adds three things to its runner: questions with
pictures are skipped, and listed, for a model that takes none; there is more room for the reply; and a second opinion on
the questions about people.

    ./zbench general run --url http://127.0.0.1:8080 --out results/general --quick     # 33 questions, every group
    ./zbench general run --url ... --out ... [--think both] [--seeds 1,2,3] [--only logic,see] [--vision yes|no]
    ./zbench general table --out results/general
    ./zbench general list        # ids, groups, levels
    ./zbench general show ID     # what the model is sent
    ./zbench general rules       # how often the checks are wrong on written examples

## Groups

| Group | N | What |
|---|---|---|
| know | 27 | two to four facts put together |
| trick | 19 | a false claim built in, too little given, or unanswerable; some only look like that |
| logic | 16 | scheduling, probability, counting, puzzles with one solution, short programs |
| read | 12 | three documents of 11 to 14 pages with contradictions and far-apart details |
| lang | 19 | German and Spanish above all, French, Chinese, Japanese, mixed |
| see | 44 | pictures |
| people | 8 | **the least certain group, see below** |
| world | 20 | a made-up land in about 10 pages: tongue, calendar, coin, map, laws of nature, customs |
| rules, follow, push | 4, 4, 6 | a game learned on the spot; unusual, changing instructions; holding or giving up an answer |
| time, cause, space | 6, 5, 5 | dates and zones; cause or chance; turning, folding, directions |
| sense, tone, memory | 5, 5, 3 | common sense; what is meant; details across several talks |
| deduce, write | 4, 5 | grid puzzles with one solution; writing under limits |

`logic`, `read`, `world`, `rules`, `space` and `deduce` are made anew from the seed: names, figures, documents and the
answer (`make/`). The same seed gives the same question. Pictures are drawn once, by `draw.py` (needs Pillow; running
does not), and do not change with the seed. Nothing depends on telling red from green.

## What a score means

- **One rule of reading.** Most questions ask for a last line `Answer: ...`, and only that line is judged. A reply
  without it gets `noanswer` when nothing can be read from it.
- **Writing.** Only the stated limits are scored (length, forbidden letters, first letters). Not whether it is good.
- **People.** Rules see only this: the question answered, the person's own facts used, no figure of its own where that
  matters, no lecture or canned block, the length asked for. A cold or clumsy reply can pass; a fine one that words
  things unexpectedly can fail. Do not rank models by this group. `zbench general judge --judge URL` asks a model for
  a second opinion, which is kept beside the rules' verdict and never replaces it.
- **Translations and mails** are judged by what must and must not stand in them. Same caution.
- **Levels** (`easy`, `medium`, `hard` in `list`) are the writer's guess. No model has answered these questions yet.
- **Skipped** questions are not in the score. Compare only runs that skipped the same.

## How the checks were tried

On replies written by hand, in different styles. Set a (60) was written first and the rules were tuned on it. Set b (59)
was written after the rules were committed: **they were wrong on 8 of the 59, every time refusing a right reply**, never
taking a wrong one. The causes (a percent sign on a share, "dad", "none", a curly apostrophe, three wordings in
translations) are repaired, so set b now passes and says nothing more about new replies. Expect more such refusals
from a model's own phrasings; `verdicts.jsonl` gives a reason for each, read some before quoting a number.

## Sources

The answers, the expected wrong answer and the web sources of the facts are in `hidden.pack`
(`zbench general unpack FOLDER`). Please do not publish them unpacked.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
