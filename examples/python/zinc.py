#!/usr/bin/env python3
"""Zinc from Python with ctypes only.

    ZINC_LIB=/path/to/libzinc.so python3 zinc.py "why is the sky blue?" [MODEL_DIR]
"""
import ctypes as c
import json
import os
import sys


class Options(c.Structure):
    _fields_ = [("size", c.c_size_t), ("model_dir", c.c_char_p), ("experts_file", c.c_char_p),
                ("context_length", c.c_uint64), ("device", c.c_int32), ("threads", c.c_uint32),
                ("parallel", c.c_uint32), ("drafting", c.c_int32), ("ram_limit_bytes", c.c_uint64),
                ("vram_keep_bytes", c.c_uint64), ("expert_cache_max_bytes", c.c_uint64),
                ("log", c.c_void_p), ("log_user", c.c_void_p),
                ("progress", c.c_void_p), ("progress_user", c.c_void_p)]


class Params(c.Structure):
    _fields_ = [("size", c.c_size_t), ("max_tokens", c.c_uint32), ("temperature", c.c_float),
                ("top_p", c.c_float), ("top_k", c.c_int32), ("has_seed", c.c_int32),
                ("seed", c.c_uint64)]


class Event(c.Structure):
    _fields_ = [("type", c.c_int), ("finish", c.c_int), ("text", c.c_char_p),
                ("text_len", c.c_size_t), ("tool_name", c.c_char_p),
                ("tool_arguments", c.c_char_p)]


EventFn = c.CFUNCTYPE(c.c_int, c.c_void_p, c.POINTER(Event))
THINKING, TEXT, TOOL_CALL, DONE = 1, 2, 3, 4


class Zinc:
    def __init__(self, model_dir=None, lib=None, **options):
        self.lib = c.CDLL(lib or os.environ.get("ZINC_LIB", "libzinc.so"))
        self.lib.zinc_last_error.restype = c.c_char_p
        self.lib.zinc_last_error.argtypes = [c.c_void_p]
        self.lib.zinc_close.argtypes = [c.c_void_p]
        self.lib.zinc_chat.argtypes = [c.c_void_p, c.c_char_p, c.POINTER(Params), EventFn,
                                       c.c_void_p, c.c_void_p]
        o = Options()
        self._check(self.lib.zinc_options_init(c.byref(o), c.c_size_t(c.sizeof(o))))
        o.model_dir = model_dir.encode() if model_dir else None
        for name, value in options.items():
            setattr(o, name, value.encode() if isinstance(value, str) else value)
        self.engine = c.c_void_p()
        self._check(self.lib.zinc_open(c.byref(o), c.byref(self.engine)))

    def _check(self, status):
        if status != 0:
            raise RuntimeError(self.lib.zinc_last_error(None).decode() or f"zinc status {status}")

    def chat(self, messages, max_tokens=512, temperature=None, on_event=None):
        """Returns the answer. on_event(type, text, name, arguments) sees the reply as it
        comes; a true result stops it."""
        answer = []

        def event(_, pointer):
            e = pointer.contents
            if e.type == TEXT:
                answer.append(e.text.decode("utf-8", "replace"))
            if on_event and on_event(e.type, e.text.decode("utf-8", "replace"),
                                     e.tool_name.decode(), e.tool_arguments.decode()):
                return 1
            return 0

        p = Params()
        self._check(self.lib.zinc_params_init(c.byref(p), c.c_size_t(c.sizeof(p))))
        p.max_tokens = max_tokens
        if temperature is not None:
            p.temperature = temperature
        self._check(self.lib.zinc_chat(self.engine, json.dumps(messages).encode(), c.byref(p),
                                       EventFn(event), None, None))
        return "".join(answer)

    def close(self):
        if self.engine:
            self._check(self.lib.zinc_close(self.engine))
            self.engine = c.c_void_p()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


if __name__ == "__main__":
    def show(kind, text, name, arguments):
        if kind == TEXT:
            print(text, end="", flush=True)
        if kind == TOOL_CALL:
            print(f"\n[tool {name} {arguments}]")

    question = sys.argv[1] if len(sys.argv) > 1 else "Say hello."
    with Zinc(sys.argv[2] if len(sys.argv) > 2 else None) as zinc:
        zinc.chat([{"role": "user", "content": question}], on_event=show)
    print()
