# front desk tools

Small things for the PC at the front desk. Install: ./install.sh (copies bin/ to ~/.local/bin and adds the login entry).

    deskfix               all fixes
    deskfix printers      bring back printers and the scanner that did not come up
    deskfix printers --boot     what the login entry runs: wait for the hardware first
    deskfix keys          the till hotkeys stop working after the screen locks, this re-registers them
    stock-labels CSV      print shelf labels (old, still used on delivery days)

deskfix talks to the hardware only through `lpx` and `svcctl`, see docs/tools.md.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
