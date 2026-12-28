# Embedding Zinc in your program

Zinc runs the Qwen4-35B-A3B language model on one computer. `libzinc` is that engine as a
library with a C interface, so your program can load the model and talk to it itself, with no
server in between. The interface is one header, [`include/zinc.h`](../include/zinc.h).

This is **version 0**: names, fields and behaviour may change until version 1.

## Build

You need Zig 0.17 and, for the model, what `zn` needs (`zn pull` downloads it; the library
never downloads anything).

```sh
zig build lib --release=fast   # zig-out/lib/libzinc.so, a static libzinc.a, zig-out/include/zinc.h
zig build test-capi            # tries it from C, C++ and Python on a tiny test model
```

Like `zn`, the library is built for the processor of the computer you build on. To give it to
others, add `-Dcpu=x86_64_v3`.

## The smallest program

```c
#include <stdio.h>
#include <zinc.h>

static int on_event(void *user, const zinc_event *ev) {
    if (ev->type == ZINC_EVENT_TEXT) fputs(ev->text, stdout);
    return 0; // nonzero stops the reply
}

int main(void) {
    zinc_engine *engine;
    if (zinc_open(NULL, &engine) != ZINC_OK) return fprintf(stderr, "%s\n", zinc_last_error(NULL)), 1;
    zinc_chat(engine, "[{\"role\":\"user\",\"content\":\"Say hello.\"}]", NULL, on_event, NULL, NULL);
    zinc_close(engine);
}
```

```sh
cc hello.c -Izig-out/include -Lzig-out/lib -lzinc -Wl,-rpath,$PWD/zig-out/lib -o hello
```

Fuller examples: [`examples/c/chat.c`](../examples/c/chat.c) and
[`examples/python/zinc.py`](../examples/python/zinc.py) (ctypes only).

## Talking to the model

- `zinc_chat` takes the JSON of `/v1/chat/completions`: the `messages` array, or an object with
  `messages`, `tools`, `stop`, `response_format`, `reasoning_effort` and the sampling fields.
  Events are thinking, text, tool call and done. To answer a tool call, add the assistant
  message and a `tool` message to your list and call again. The engine reuses the work it did
  on the start of the conversation.
- `zinc_complete` continues raw text with no chat template.
- Return nonzero from the event callback, or call `zinc_cancel` from any thread, to stop.
- Every function returns a status. `zinc_last_error` has the sentence, for the calling thread.

## Threads

- `zinc_chat` and `zinc_complete` may be called from several threads. `options.parallel` of
  them generate at once; more wait their turn.
- Callbacks for a reply come on the thread that made the call. The log callback may come from
  any thread.
- One engine per process. A second `zinc_open` fails until the first is closed.
- `zinc_close` cancels what runs and waits for it.

## Memory

The model is large: plan on 16 GB of RAM or more, and a graphics card helps a lot. The engine
sizes itself to what is free when it opens. `ram_limit_bytes`, `vram_keep_bytes` and
`expert_cache_max_bytes` limit it. `zinc_trim` gives back saved conversation state and caches
while nothing runs. `zinc_close` gives back the rest; the graphics driver may keep some
memory and threads of its own until the process ends.

**There is no memory governor.** `zn serve` watches free memory while it runs and gives some back;
the library does not. Your program must set the limits itself and leave RAM free for everything
else on the computer.

## What the library leaves alone, and what it does not

It writes nothing to stdout or stderr (set `options.log` to see its messages), installs no
signal handler, never ends the process on purpose, starts no other program or server, and does
not change priorities, the locale, the working directory or environment variables.

It does read files and write some: the model, Zinc's cache of prepared weights under
`~/.zinc/cache` when there is a graphics card, and nothing else. It reads the same `ZINC_*`
environment variables as `zn`. It does not read `zn`'s saved `config.json`.

A panic inside the engine ends your program: Zig cannot unwind, so a bug ends in an
abort, with the message in your log. A model file that is truncated or replaced while it is
open ends the process too (SIGBUS). If that matters, run the engine in a process of its own.

A graphics card that fails during a reply gives `ZINC_ERR_DEVICE`; close the engine and open
it again. A card that was never tried with this driver (AMD and Intel) is not used with
`ZINC_DEVICE_AUTO` until `zn` has tried it once; naming the card by number uses it anyway.

## Not promised yet

- The interface and the ABI (version 0).
- Images.
- What `zn serve` does while it runs: saved conversations on disk, and giving video memory
  back when another program wants it.
- Release downloads of the library: build it yourself.
- Windows (`zinc.dll`) and macOS (`libzinc.dylib`) cross-build but have never been run. Only
  Linux is tested.

## Licence

The same as Zinc's: [MIT](../LICENSE-MIT) or [Apache-2.0](../LICENSE-APACHE), as you like (bundled parts:
[THIRD_PARTY.md](../THIRD_PARTY.md)). The model has its own licence.
