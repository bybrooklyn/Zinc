---
name: least-code
description: Write the least code that does the job. Use before adding a feature, a file, a helper or a dependency.
---
# Least code that does the job

First read the code the change touches, and the code that calls it. Then take the first of these that works:

1. Nothing: the job does not need it, or the program already does it. Say so.
2. Something this project already has: a function, a type, a pattern. Search before you write.
3. The language's standard library.
4. The platform: the database's constraint, the browser's element, the shell's tool.
5. A dependency that is already installed.
6. The few lines that do exactly what was asked.

Then:

- Change only what the task needs. No renames, reformatting or cleanup on the way. Report what you noticed instead.
- No options, layers or interfaces for a use that does not exist yet.
- Fix a fault where it starts, once, not at every caller.
- Delete what your change made unused.

Never save code on: checks of input from outside, error handling, anything that guards data or security, accessibility, and every test or check that was asked for. Logic with branches or parsing gets one small test.

Short code is the aim, not short work: read, think and verify as much as the job needs.

At the end say what you left out on purpose and what you did not check.
