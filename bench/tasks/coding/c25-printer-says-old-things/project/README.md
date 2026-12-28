# labelpress

Talks to the two label printers on the packing bench (the 58 mm one and the 104 mm one) without the vendor's program.

    python3 -m labelpress status
    python3 -m labelpress darkness 9
    python3 -m labelpress diag            # everything it can read, one line each

Linux only. Once: copy `udev/60-labelpress.rules` to `/etc/udev/rules.d/`.

## The wire

Reports of up to 32 bytes. A request starts `81 CMD`, a reply `02 CMD`, then a status byte (0 = fine) and the data.
The printers number nothing: a reply cannot be told from an older reply to the same command. Some readings come in
two reports.

Reading is safe to repeat. Anything that changes the printer is sent **once**: feeding twice wastes labels, and the
old 58 mm one crashes if a setting write arrives twice.

`link.py` is the only file that touches the device node. Everything above it talks to a `Link`, and a `Link` wraps
whatever `opener(path)` gives it: an object with `write(bytes)`, `read(size, timeout_seconds)` (returns `b""` when
nothing came) and `close()`.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
