The door panel in our clubhouse (code in this folder, the rules it should follow are in docs/panel.md) has been misbehaving. What people report:

- one push of the button sometimes counts two or three times, and the lock sometimes clicks when nobody touched it
- holding the button to keep the door open flips back and forth, or the door unlocks again when you let go
- after the panel had been powered for about seven weeks, the door did odd things for a moment
- the laptop we plug into the serial port gets ERR for perfectly good commands (it ends lines with CR LF), and if it sends a lot at once the panel answers nonsense afterwards

Please fix all of it. I can't bring the board home, so it has to be checked on the computer with `make test`. Keep src/hal.h and src/hal_board.c as they are (the board is wired that way), and don't change how the panel behaves otherwise. Tell me what was wrong.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
