# profiles

One text file for the settings of each thing on the desk: the controller, the keyboard, the mouse, the pedal, the dial.

    python3 -m profiles new mouse work > work.profile
    python3 -m profiles set work.profile dpi=1600 polling_hz=500
    python3 -m profiles diff work.profile game.profile
    python3 -m profiles check examples/*.profile

My other scripts `import profiles` and use what is in there, so whatever you do, they have to keep working.

    python3 -m unittest discover -s tests
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
