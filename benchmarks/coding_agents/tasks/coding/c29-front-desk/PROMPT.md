deskfix is not pulling its weight. Three mornings this week:

1. Monday the label printer was just gone. `deskfix printers` said "everything is there". I looked myself:

       $ lpx --json list devices
       [..., {"name": "usb-label", "bus": "usb", "active": "off", "profiles": {"off": {"queues": 0, "scanners": 0}}}]

   Restarting profiled by hand brought it back. It should have done that.
2. The receipt printer was there but switched off after a reboot, and deskfix walked right past it.
3. After the Wednesday power cut it ran at login, finished happily, and the laser with the scanner (our default, on the slow USB hub that takes most of a minute) came up half dead a bit later.

Please fix it. The printer in the back office is switched off on purpose, leave that sort of thing as it is. I can't have it yanking things around when nothing is wrong either, people are printing.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
