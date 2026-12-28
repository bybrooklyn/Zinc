# hearth

Our heating controller has a serial port and a manual with three readable pages. This talks to it: a little live view
for the hallway tablet and a command to edit the weekly plan.

    node tools/show.js          # against the pretend controller
    node --test

## How the controller talks

A link is anything with `write(bytes)`, `onData(callback)` and `close()`. One request is one frame
`[0x5a, command, a, b]`, the answer is `[0xa5, command, x, y]`. **The answer does not say which request it is for**
beyond the command, and the controller works on one thing at a time.

The weekly plan is seven days; each day is read and written with its own request. Written days are only held: the
controller takes the new plan over, all seven at once, when Sunday is written. Reading gives the plan in force.

`HeatClient` in lib/client.js is the only thing that should be used from outside: `temperature(room)`, `target(room)`,
`setTarget(room, degrees)`, `readWeek()`, `saveWeek(days)`, `close()`.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
