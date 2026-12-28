# lpx and svcctl (vendor tools, we only call them)

    lpx ping                          exit 0 when the print system answers
    lpx default                       name of the default queue ("" when none is up)
    lpx --json list devices           [{"name", "bus": "usb"|"net"|"bt", "active": profile,
                                        "profiles": {profile: {"queues": n, "scanners": m}}}]
    lpx --json list queues            [{"name", "device"}]
    lpx --json list scanners          [{"name", "device"}]
    lpx set-profile DEVICE PROFILE    "off" is always a profile
    svcctl restart SERVICE            services: spooler, profiled (profiled reads the hardware)

profiled keeps what it last knew in $XDG_STATE_HOME/deskd (or ~/.local/state/deskd):

    saved-profiles    DEVICE=PROFILE     the profile a device should have. "off" means somebody switched it off.
    saved-default     default=QUEUE      a queue is called DEVICE.FUNCTION

A device has every profile it offers only when profiled managed to read it; if it was busy at that moment
it offers less, sometimes only "off", until profiled is restarted. Bluetooth devices change their profiles
on their own all day (battery saving), that is normal.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
