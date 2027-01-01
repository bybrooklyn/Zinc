# stretch

Reminds you to get up. Two parts that share one settings file (`~/.config/stretch/settings.json`):

- `breaks/daemon.py` sits in the background, reads the file before every reminder and writes into it
  what it needs to remember (snooze, last break).
- `breaks/panel.py` is what the settings window shows and does. The window itself is drawn by the desktop
  shell, which only calls `Panel`:
  - `Panel(path)` when the window opens
  - `shown`: what the fields show, a dict with the keys of `DEFAULTS`
  - `set(key, value)`: a field changed (text fields pass a string, ticks True or False)
  - `toggle_day(day)`: one of the quiet-day buttons
  - `save()`: True when the settings are on disk, otherwise False; `message` is the line under the buttons
  - `cancel()`: back to what is saved; `reset()`: the fields show the defaults (saved with Save)

A break every 5 to 240 minutes, volume 0 to 100.

Tests: `python3 -m unittest`
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
