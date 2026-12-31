# calc

`calc FORMULA [name=value ...]` prints the value of a formula.

Numbers (`2`, `0.5`), names (`x`, `rate_2`), `+ - * /`, a minus before a value, brackets, and the functions `min(a, b)`, `max(a, b)`, `abs(a)`, `sqrt(a)`. All values are 64-bit floating point. `*` and `/` bind tighter than `+` and `-`; equal signs group from the left.

An error is one line, `column N: WHY`, with the column counted from 1 in characters, and the exit code 1:

- `column 3: unexpected ')'` for a sign or word that does not fit, `column 5: unexpected end` at the end of the formula (one behind its last character);
- `column 1: unknown name 'x'`, `column 1: unknown function 'f'`, `column 1: min takes 2 values`;
- `column 3: division by zero`, at the `/`.

## Planned

- `a ^ b`, the power. It groups from the right (`2^3^2` is 512) and binds tighter than a minus before it (`-2^2` is -4), but a minus may follow it (`2^-1` is 0.5).
- `a < b`, `a <= b`, `a > b`, `a >= b`, `a == b`, `a != b`: 1 when it is so, else 0. They bind looser than everything else but `let`, and cannot follow each other: in `1 < 2 < 3` the second `<` is unexpected.
- `if(c, a, b)`: `a` when `c` is not 0, else `b`. Only the side that is taken is evaluated: `if(x == 0, 0, 1/x)` never divides by zero. With another number of values: `column N: if takes 3 values`.
- `let name = value; formula`: the name holds inside the formula behind the `;`, not in its own value. It hides an outer name. It may stand wherever a formula may, also in brackets and as a value of a function. `let` and `if` cannot be names of values.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
