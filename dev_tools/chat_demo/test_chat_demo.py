#!/usr/bin/env python3
"""Unit tests for chat-demo's fake server framing (python3 dev_tools/chat_demo/test_chat_demo.py).

The demo's promise is byte-level: every event the fake model sends must arrive as a
well-formed SSE frame (`data: {...}\n\n`, optionally `event: zinc\n` first), and the
canned payloads must carry the fields `zn chat` reads.
"""
import importlib.util, json, os, sys, unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
_spec = importlib.util.spec_from_file_location(
    "chat_demo", os.path.join(os.path.dirname(os.path.abspath(__file__)), "chat-demo.py"))
cd = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cd)


def parse_frame(frame):
    """One SSE frame -> (event-or-None, payload); blank lines separate frames."""
    assert frame.endswith(b"\n\n"), frame
    lines = frame.decode().split("\n")
    assert lines[-1] == "" and lines[-2] == "", lines
    event, data = None, None
    for ln in lines[:-2]:
        assert ln, lines
        if ln.startswith("event: "):
            event = ln[len("event: "):]
        elif ln.startswith("data: "):
            data = json.loads(ln[len("data: "):])
        else:
            raise AssertionError(f"bad SSE line: {ln!r}")
    return event, data


class TestSse(unittest.TestCase):
    def test_plain_frame(self):
        self.assertEqual(parse_frame(cd.sse({"a": 1})), (None, {"a": 1}))

    def test_named_frame(self):
        self.assertEqual(parse_frame(cd.sse({"a": 1}, event="zinc")), ("zinc", {"a": 1}))

    def test_empty_event_name_is_no_event(self):
        self.assertEqual(parse_frame(cd.sse({"a": 1}, event="")), (None, {"a": 1}))

    def test_roundtrip_nested_unicode_and_newlines(self):
        payload = {"choices": [{"delta": {"content": "héllo\nworld \"q\" \\"}}], "n": None}
        self.assertEqual(parse_frame(cd.sse(payload, event="zinc")), ("zinc", payload))

    def test_canned_payloads_parse(self):
        event, tool = parse_frame(cd.sse(cd.TOOL_END, event="zinc"))
        self.assertEqual(event, "zinc")
        self.assertEqual((tool["type"], tool["ok"], tool["id"]), ("tool_end", True, "t1"))
        self.assertIn("fn main", tool["preview"])
        event, ap = parse_frame(cd.sse(cd.APPROVAL, event="zinc"))
        self.assertEqual(event, "zinc")
        self.assertEqual((ap["type"], ap["name"]), ("tool_approval", "run_code"))
        self.assertEqual(ap["args"], {"cmd": "zig build test"})
        # the reply is the markdown the header promises: heading, code fence, table row
        for needle in ("# Hello", "```zig", "| answer | 42 |"):
            self.assertIn(needle, cd.REPLY)


if __name__ == "__main__":
    unittest.main()
