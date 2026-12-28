# Moth Cellar

A small turn-based puzzle: push every crate onto a mark while the moths flutter about.

    node bin/play.js maps/first.txt 17        then type n, e, s, w, u (undo), save NAME, load NAME, q

## Rules

- You move one square north, east, south or west. Walking into a crate pushes it if the square behind it is free.
- `~` is wet floor. Whoever steps or is pushed onto it keeps sliding in the same direction: up to the first dry
  square, or up to the last square before a wall, a crate or a moth.
- After your move every moth picks a direction by the dice and flies one square, unless something is in the way.
- A move that walks into something is not a move: no turn passes.
- `u` takes back the last turn, as often as you like.

A seed and a list of moves always give the same game. The daily cellar on the club page relies on that, and so do
the best-score lists.

## Map signs

    #  wall      .  mark       $  crate      *  crate on a mark
    ~  wet       @  you        m  moth
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
