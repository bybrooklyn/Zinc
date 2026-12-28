I want to be able to look into and edit our Lanternfold saves. There is no documentation for the format; the five files in `saves/` and the notes next to them are all there is.

Please write `lsave.py` in the project root (Python 3, standard library only) with two commands:

    python3 lsave.py read SAVE            # prints the save as JSON on stdout
    python3 lsave.py write FILE.json SAVE # builds a save file from such JSON

The JSON has at least these keys:

- `version` (the format version in the file, 1 before the autumn update, 2 after it)
- `name`, `level`, `gold`, `hp`, `max_hp`
- `play_seconds` (the exact number stored, not the rounded time on screen)
- `stern` (true or false)
- `bag`: a list of `{"item": <number used in the file>, "qty": <count>}`, in file order
- `pet`: `{"name": ..., "level": ...}` or `null`
- `lamp`: the percentage, or `null` in saves without a lamp

What I expect from it:

- Reading a save and writing the JSON back gives the very same bytes. You may put more keys into the JSON if you need them for that.
- I can change any of the values above in the JSON (also add or remove the pet or bag entries) and `write` produces a save the game will load.
- `write` must not silently cut a value down: if something does not fit into the file format of that version, it ends with a non-zero exit code and writes no file.
- `read` ends with a non-zero exit code on a damaged or cut-off file instead of printing nonsense.
- The files in `saves/` are our only copies. Do not change them.

In your reply, tell me how the format is laid out and which parts, if any, you could not work out.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
