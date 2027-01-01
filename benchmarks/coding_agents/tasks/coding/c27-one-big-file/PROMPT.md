profiles.py has become a monster, 1500 lines, and every time I add a setting for one device I break another. Please split it up:

- one module per kind of device (pad, keys, mouse, pedal, dial), with its parse, dump, describe and advise,
- what they share in one place and only once (no two functions that are the same code),
- no file over 400 lines and no function over 60 lines.

It must behave exactly as before, down to the wording and order of warnings and what gets written to files. Everything I can import from `profiles` today I want to be able to import from `profiles` afterwards. The little differences between devices are on purpose or at least people's files rely on them now, so don't "fix" them.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
