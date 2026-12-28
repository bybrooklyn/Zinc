---
name: python
description: Python 3.12 to 3.14 code, its newer standard library and removed parts. Use before writing or fixing .py files.
---
# Python

First: `python3 --version`, and `requires-python` in pyproject.toml. Do not use what the lowest allowed version lacks (marked below).

## 1. Gone or changed

- `distutils` and `imp` are removed (3.12): use `shutil`, `sysconfig`, `importlib`.
- `pip install` into the system Python is often refused: use the project's venv (`python3 -m venv .venv`), or `uv` if the project has `uv.lock`.
- 3.14: `multiprocessing` on Linux starts workers with `forkserver`, not `fork`. Workers must be importable top-level functions, under `if __name__ == "__main__":`, and they do not see globals set at run time.
- 3.14: `asyncio.get_event_loop()` with no running loop raises. Start with `asyncio.run(main())`.

```python
import asyncio
from datetime import datetime, UTC

async def main():
    try:
        asyncio.get_running_loop()
    except RuntimeError:
        raise AssertionError("inside run there is a loop")
    return datetime.now(UTC)  # utcnow() is deprecated and has no time zone

assert asyncio.run(main()).tzinfo is UTC
```

## 2. Newer standard library (check the version)

```python
import asyncio, itertools, tomllib
from pathlib import Path
from dataclasses import dataclass
from typing import Self, override

type Pair[T] = tuple[T, T]                      # 3.12

def first[T](xs: list[T]) -> T:                  # 3.12, no TypeVar
    return xs[0]

@dataclass(slots=True, frozen=True, kw_only=True)
class Point:
    x: int = 0
    def moved(self) -> Self:                     # 3.11
        return Point(x=self.x + 1)

class Base:
    def name(self) -> str: return "base"

class Child(Base):
    @override                                    # 3.12
    def name(self) -> str: return "child"

assert list(itertools.batched("abcde", 2))[-1] == ("e",)   # 3.12
assert tomllib.loads("a = 1") == {"a": 1}                   # 3.11
assert first([1]) == 1 and Point().moved().x == 1

async def get(n):
    await asyncio.sleep(0)
    return n

async def main():
    async with asyncio.TaskGroup() as tg:        # 3.11: cancels the rest on an error
        a, b = tg.create_task(get(1)), tg.create_task(get(2))
    async with asyncio.timeout(1):               # 3.11
        await get(0)
    return a.result() + b.result()

assert asyncio.run(main()) == 3
for d, _, files in Path(".").walk():             # 3.12
    break
```

## 3. 3.14 only

```python
import sys
if sys.version_info >= (3, 14):
    from string.templatelib import Template
    name = "x"
    assert isinstance(t"hi {name}", Template)    # a t-string is not a str
    class Node:
        next: Node | None = None                 # no quotes: annotations are lazy
    from compression import zstd
    assert zstd.decompress(zstd.compress(b"a")) == b"a"
```

## 4. Mistakes to check for

```python
def add(x, into=None):          # WRONG: into=[]  (one list shared by all calls)
    into = [] if into is None else into
    into.append(x)
    return into

assert add(1) == [1] and add(2) == [2]
fs = [lambda i=i: i for i in range(3)]   # without i=i all return 2
assert [f() for f in fs] == [0, 1, 2]
assert list(zip([1], [2], strict=True)) == [(1, 2)]   # strict finds uneven lengths
```

- `open(..., encoding="utf-8")`. `subprocess.run([...], check=True)` with a list, not `shell=True` with joined text.
- No bare `except:`. Catch what you can handle; `raise X from e` keeps the cause.

## 5. Run and test

- Use the project's tools: `uv run pytest`, `.venv/bin/python -m pytest -k name -x`, or `python3 -m unittest -k name`.
- `python3 -m compileall -q src` finds syntax errors. Type check only with what the project configures (mypy, pyright).
- Read a traceback from the bottom: the last line is the error, the lowest frame in the project's code is where to look.
