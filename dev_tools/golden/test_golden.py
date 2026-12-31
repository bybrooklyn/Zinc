"""Unit tests for the golden-fixture generators (run: python3 dev_tools/golden/test_golden.py).

Pins the small pure helpers the Zig tests rely on as oracles: BF16 conversion must
match src/model_files/packages/safetensors.zig exactly, PLE n-gram ids must give one row per token,
and gen_unicode ranges must cover the whole category.
"""
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import numpy as np

import gen_unicode
import ple_hash
import qwen4_ref
import ref_ops
import st_io

try:
    import make_chat_cases
except ImportError:  # jinja2 not installed everywhere
    make_chat_cases = None


class StIo(unittest.TestCase):
    def test_bf16_round_trip_exact_for_finite(self):
        rng = np.random.default_rng(0)
        u = rng.integers(0, 0x7F80, 2000, dtype=np.uint16)  # finite, non-negative
        back = st_io.f32_to_bf16(st_io.bf16_to_f64(u).astype(np.float32))
        self.assertTrue((back == u).all())

    def test_bf16_ties_to_even_and_overflow(self):
        # halfway between two bf16 neighbours rounds to the even one (Zig-pinned)
        self.assertEqual(int(st_io.f32_to_bf16(np.array([1.00390625], np.float32))[0]), 0x3F80)
        self.assertEqual(int(st_io.f32_to_bf16(np.array([1.01171875], np.float32))[0]), 0x3F82)
        self.assertEqual(int(st_io.f32_to_bf16(np.array([np.inf], np.float32))[0]), 0x7F80)
        self.assertEqual(int(st_io.f32_to_bf16(np.array([-np.inf], np.float32))[0]), 0xFF80)
        # max finite f32 overflows to inf, as in safetensors.zig
        mx = np.array([0x7F7FFFFF], dtype=np.uint32).view(np.float32)
        self.assertEqual(int(st_io.f32_to_bf16(mx)[0]), 0x7F80)
        self.assertEqual(int(st_io.f32_to_bf16(np.array([-0.0], np.float32))[0]), 0x8000)

    def test_bf16_nan_stays_nan_with_sign(self):
        # safetensors.zig: a NaN must not overflow to 0/inf when the rounding add carries
        for bits in (0xFFFF8000, 0x7FFF8000, 0xFFFFFFFF, 0x7FFFFFFF, 0x7F800001, 0xFFC00000):
            f = np.array([bits], dtype=np.uint32).view(np.float32)
            u = st_io.f32_to_bf16(f)
            self.assertTrue(np.isnan(st_io.bf16_to_f64(u)[0]), hex(bits))
            self.assertEqual(int(u[0]) >> 15, bits >> 31, hex(bits))

    def test_safetensors_round_trip_all_dtypes(self):
        tensors = {
            "bf": ("BF16", np.array([[0, 16256, 49024]], dtype=np.uint16)),
            "f": ("F32", np.array([1.5, -2.5], dtype=np.float32)),
            "i": ("I64", np.array([0, -1, 2**62], dtype=np.int64)),
            "empty": ("F32", np.zeros((0, 3), dtype=np.float32)),
            "scalar": ("F32", np.array(3.25, dtype=np.float32)),
        }
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "m.safetensors"
            st_io.write_safetensors(p, tensors)
            out = st_io.read_safetensors(p)
        self.assertNotIn("__metadata__", out)
        self.assertEqual(out["bf"].tolist(), [[0.0, 1.0, -1.0]])
        self.assertEqual(out["f"].tolist(), [1.5, -2.5])
        self.assertEqual(out["i"].tolist(), [0, -1, 2**62])
        self.assertEqual(out["empty"].shape, (0, 3))
        self.assertEqual(out["scalar"].shape, ())
        self.assertEqual(float(out["scalar"]), 3.25)

    def test_safetensors_unsupported_dtype_raises(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "m.safetensors"
            st_io.write_safetensors(p, {"x": ("F16", np.zeros(2, np.uint16))})
            with self.assertRaisesRegex(ValueError, "unsupported dtype F16 for x"):
                st_io.read_safetensors(p)


class RefOps(unittest.TestCase):
    def test_silu_softplus_extremes(self):
        x = np.array([-1000.0, 0.0, 1000.0])
        np.testing.assert_array_equal(ref_ops.sigmoid(x), [0.0, 0.5, 1.0])
        np.testing.assert_array_equal(ref_ops.softplus(x), [0.0, np.log(2), 1000.0])
        np.testing.assert_array_equal(ref_ops.silu(x), [0.0, 0.0, 1000.0])

    def test_rms_norm_group_equivalence_and_zero(self):
        x = np.arange(12, dtype=float).reshape(2, 6) + 1
        w = np.full(6, 0.5)
        whole = ref_ops.rms_norm(x, w, 1e-6, group=6)
        grouped = ref_ops.rms_norm(x, w, 1e-6, group=3)  # per-group norm, same (1+w) factor
        np.testing.assert_allclose(whole, ref_ops.rms_norm(x, w, 1e-6))
        self.assertFalse(np.allclose(whole, grouped))
        # zero input stays zero regardless of eps/weight; (1+w) with w=-1 zeroes anything
        np.testing.assert_array_equal(ref_ops.rms_norm(np.zeros((2, 6)), w, 1e-6), np.zeros((2, 6)))
        np.testing.assert_array_equal(ref_ops.rms_norm(x, np.full(6, -1.0), 1e-6), np.zeros((2, 6)))

    def test_causal_conv1d_causality_dilation_empty(self):
        x = np.array([[1.0], [2.0], [3.0], [4.0]])
        # kernel [10, 20]: out[t] = 20*x[t] + 10*x[t-1]; taps before 0 contribute nothing
        np.testing.assert_array_equal(ref_ops.causal_conv1d(x, np.array([[10.0, 20.0]])), [[20], [50], [80], [110]])
        np.testing.assert_array_equal(
            ref_ops.causal_conv1d(x, np.array([[10.0, 20.0]]), dilation=2), [[20], [40], [70], [100]])
        # every tap past the start: only the current tap survives at t=0
        np.testing.assert_array_equal(ref_ops.causal_conv1d(x[:2], np.array([[10.0, 20.0, 30.0]])), [[30], [80]])
        self.assertEqual(ref_ops.causal_conv1d(np.zeros((0, 2)), np.zeros((2, 3))).shape, (0, 2))

    def test_rope_and_apply_rope_partial(self):
        cos, sin = ref_ops.rope_cos_sin(np.array([0]), 4, 10000.0)
        np.testing.assert_array_equal(cos, np.ones((1, 4)))
        np.testing.assert_array_equal(sin, np.zeros((1, 4)))
        x = np.arange(8, dtype=float).reshape(1, 8)
        got = ref_ops.apply_rope(x, np.array([[1.0, 0.0]]), np.array([[0.0, 1.0]]))
        # first pair rotates to (-x1, x0); the unrotated tail is untouched
        np.testing.assert_array_equal(got, [[0, 0, 2, 3, 4, 5, 6, 7]])
        ident = ref_ops.apply_rope(x, np.ones((1, 8)), np.zeros((1, 8)))
        np.testing.assert_array_equal(ident, x)


class PleHash(unittest.TestCase):
    def test_is_prime_edges(self):
        for p in (2, 3, 5, 97, 7919):
            self.assertTrue(ple_hash._is_prime(p), p)
        for c in (-7, 0, 1, 4, 9, 561, 7921):
            self.assertFalse(ple_hash._is_prime(c), c)

    def test_find_nth_prime_after(self):
        self.assertEqual(ple_hash.find_nth_prime_after(49, 1), 53)
        self.assertEqual(ple_hash.find_nth_prime_after(49, 4), 67)
        self.assertEqual(ple_hash.find_nth_prime_after(2, 1), 3)
        self.assertEqual(ple_hash.find_nth_prime_after(50, 0), 50)

    def test_multipliers_odd_bounded_and_empty(self):
        for vocab in (0, 1, 320, 248320, 10**12, 2**63 - 1):
            ms = ple_hash.build_layer_multipliers(vocab, 4, 2, 999)
            self.assertEqual(len(ms), 4)
            self.assertTrue(all(m % 2 == 1 and m >= 1 for m in ms), vocab)
        self.assertEqual(ple_hash.build_layer_multipliers(320, 0, 0, 1), [])
        # deterministic, and the layer index shifts the seed
        a = ple_hash.build_layer_multipliers(320, 3, 0, 7)
        self.assertEqual(a, ple_hash.build_layer_multipliers(320, 3, 0, 7))
        self.assertNotEqual(a, ple_hash.build_layer_multipliers(320, 3, 1, 7))

    def test_head_tables_offsets_and_padding(self):
        cfg = {"ngram_size": 3, "heads_per_ngram": 2, "ngram_vocab_size_base": 50,
               "make_ngram_vocab_size_divisible_by": 16}
        sizes, offsets, padded = ple_hash.ple_head_tables(cfg, 0)
        self.assertEqual(sizes, [53, 59, 61, 67])
        self.assertEqual(offsets, [0, 53, 112, 173])
        self.assertEqual(padded, 240)
        # padding rounds up; a second PLE layer continues the prime sequence
        cfg2 = dict(cfg, ngram_size=2, heads_per_ngram=1)
        self.assertEqual(ple_hash.ple_head_tables(cfg2, 0), ([53], [0], 64))
        self.assertEqual(ple_hash.ple_head_tables(cfg2, 1)[0], [59])


class Qwen4Ref(unittest.TestCase):
    def setUp(self):
        self.m = qwen4_ref.Qwen4Ref({}, {})
        self.cfg = {"eos_token_id": 7, "ngram_size": 3, "heads_per_ngram": 2}
        self.params = {
            "pre.ple_embedding.layer_multipliers": np.array([10, 100, 1000]),
            "pre.ple_embedding.ngram_heads_vocab_sizes": np.array([1000] * 4),
            "pre.ple_embedding.ngram_heads_offsets": np.array([0, 1000, 2000, 3000]),
        }

    def test_shift_right_ignore_eos(self):
        a = np.array([1, 2, 7, 4, 5, 7, 7, 9])
        self.assertIs(self.m._shift_right_ignore_eos(a, 0, 7), a)
        # shifts never cross an EOS: positions at/before a segment start become EOS
        np.testing.assert_array_equal(self.m._shift_right_ignore_eos(a, 1, 7), [7, 1, 2, 7, 4, 5, 7, 7])
        np.testing.assert_array_equal(self.m._shift_right_ignore_eos(a, 2, 7), [7, 7, 1, 7, 7, 4, 7, 7])
        np.testing.assert_array_equal(self.m._shift_right_ignore_eos(a, 100, 7), [7] * 8)
        np.testing.assert_array_equal(self.m._shift_right_ignore_eos(np.array([], dtype=np.int64), 1, 7), [])

    def test_merge_ngram_shards_in_index_order(self):
        p = {"a.ngram_embedding.shard_2.weight": np.array([[3.0]]),
             "a.ngram_embedding.shard_0.weight": np.array([[1.0]]),
             "a.ngram_embedding.shard_1.weight": np.array([[2.0]]),
             "b.weight": np.array([[9.0]])}
        m = qwen4_ref.Qwen4Ref({}, p)
        np.testing.assert_array_equal(m.p["a.ngram_embedding.weight"], [[1.0], [2.0], [3.0]])
        np.testing.assert_array_equal(m.p["b.weight"], [[9.0]])
        self.assertFalse(any("shard_" in k for k in m.p))

    def test_ple_ngram_ids_shape_ranges_and_empty(self):
        m = qwen4_ref.Qwen4Ref(self.cfg, dict(self.params))
        ids = m.ple_ngram_ids("pre.", [1, 2, 3])
        self.assertEqual(ids.shape, (3, 4))
        for col in range(4):  # each head lands inside its own vocab slice
            self.assertTrue(((ids[:, col] >= col * 1000) & (ids[:, col] < (col + 1) * 1000)).all())
        # no tokens -> no rows (ids[-0:] would wrongly return the padding rows)
        self.assertEqual(m.ple_ngram_ids("pre.", []).shape, (0, 4))
        # eos_token_id as a list (real configs) behaves like the scalar form
        m2 = qwen4_ref.Qwen4Ref(dict(self.cfg, eos_token_id=[7, 8]), dict(self.params))
        np.testing.assert_array_equal(m2.ple_ngram_ids("pre.", [1, 2]), m.ple_ngram_ids("pre.", [1, 2]))


class GenUnicode(unittest.TestCase):
    def test_ranges_cover_to_last_codepoint(self):
        # a category still open at U+10FFFF must be closed there, not dropped
        for letter in "LMNC":
            rs = gen_unicode.ranges(letter)
            self.assertTrue(all(0 <= a <= b <= 0x10FFFF for a, b in rs), letter)
            self.assertTrue(all(rs[i][1] < rs[i + 1][0] for i in range(len(rs) - 1)), letter)
        # 'C' is still open at U+10FFFF (unassigned) and must be closed there
        self.assertEqual(gen_unicode.ranges("C")[-1][1], 0x10FFFF)

    def test_cls(self):
        self.assertEqual(gen_unicode.cls([]), "")
        self.assertEqual(gen_unicode.cls([(0x41, 0x41)]), "\\U00000041")
        self.assertEqual(gen_unicode.cls([(0x41, 0x5A), (0x61, 0x61)]), "\\U00000041-\\U0000005a\\U00000061")


@unittest.skipUnless(make_chat_cases is not None, "jinja2 not installed")
class MakeChatCases(unittest.TestCase):
    def test_effort_mapping(self):
        for effort, want in [("none", "off"), ("off", "off"), ("minimal", "low"), ("low", "low"),
                             ("medium", "high"), ("high", "high"), ("xhigh", "xhigh"),
                             ("bogus", "high"), (None, "high")]:
            _, _, got = make_chat_cases.from_openai({"messages": [], "reasoning_effort": effort})
            self.assertEqual(got, want, effort)
        # enable_thinking=false wins over any reasoning_effort
        _, _, got = make_chat_cases.from_openai(
            {"messages": [], "enable_thinking": False, "reasoning_effort": "high"})
        self.assertEqual(got, "off")

    def test_openai_tool_args_parsing_and_no_mutation(self):
        body = {"messages": [{"role": "assistant", "content": None, "tool_calls": [
            {"id": "c1", "function": {"name": "f", "arguments": "  "}},
            {"id": "c2", "function": {"name": "g", "arguments": '{"a": 1}'}},
            {"id": "c3", "function": {"name": "h", "arguments": {"b": 2}}}]}]}
        msgs, _, _ = make_chat_cases.from_openai(body)
        args = [tc["function"]["arguments"] for tc in msgs[0]["tool_calls"]]
        self.assertEqual(args, [{}, {"a": 1}, {"b": 2}])
        # the caller's body is untouched (deep copy via JSON round trip)
        self.assertEqual(body["messages"][0]["tool_calls"][0]["function"]["arguments"], "  ")
        with self.assertRaises(ValueError):
            make_chat_cases.from_openai({"messages": [{"role": "assistant", "tool_calls": [
                {"id": "c", "function": {"name": "f", "arguments": "{bad"}}]}]})

    def test_anthropic_mapping(self):
        body = {"thinking": {"type": "disabled"}, "tools": [{"name": "f"}],
                "messages": [{"role": "assistant", "content": [
                    {"type": "thinking", "thinking": "why "},
                    {"type": "thinking", "thinking": "this"},
                    {"type": "text", "text": "hi"},
                    {"type": "tool_use", "id": "t1", "name": "f", "input": {"x": 1}}]}]}
        msgs, tools, effort = make_chat_cases.from_anthropic(body)
        self.assertEqual(effort, "off")
        self.assertEqual(tools, [{"type": "function", "function":
                                  {"name": "f", "description": "", "parameters": {}}}])
        self.assertEqual(msgs[0]["reasoning_content"], "why this")
        self.assertEqual(msgs[0]["tool_calls"], [{"id": "t1", "function": {"name": "f", "arguments": {"x": 1}}}])
        # a message holding only a tool_result yields just the tool message, no empty user turn
        msgs, _, effort = make_chat_cases.from_anthropic({"messages": [
            {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "r"}]}]})
        self.assertEqual(msgs, [{"role": "tool", "tool_call_id": "t1", "content": "r"}])
        self.assertEqual(effort, "high")


if __name__ == "__main__":
    unittest.main()
