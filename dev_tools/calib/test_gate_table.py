"""gate_table prints one row per set, the baseline first, overall last (python3 dev_tools/calib/test_gate_table.py)."""
import json, os, sys, tempfile, unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gate_table import table


def rep(kls, verdict):
    mk = lambda n, kl: {"name": n, "kl_mean": kl, "top1": 0.9 - kl, "kl_p99": 10 * kl}
    return {"sets": [mk(n, k) for n, k in kls.items() if n != "overall"], "overall": mk("overall", kls["overall"]), "verdict": verdict}


class T(unittest.TestCase):
    def test_table(self):
        with tempfile.TemporaryDirectory() as d:
            specs = []
            for lab, kls, v in [("old", {"prose": 0.162, "code": 0.04, "overall": 0.1}, "fail"), ("new", {"prose": 0.05, "code": 0.04, "overall": 0.03}, "pass")]:
                p = os.path.join(d, lab + ".json")
                json.dump(rep(kls, v), open(p, "w"))
                specs.append(f"{lab}={p}")
            t = table(specs).split("\n")
            self.assertEqual([ln.split()[0] for ln in t[2:]], ["code", "prose", "overall", "verdict"])
            self.assertIn("0.1620", t[3])
            self.assertIn("0.0500", t[3])
            self.assertIn("new: pass", t[-1])

    def test_missing_set_and_verdict(self):
        # a set present in only one report renders '-'; no verdict field renders '?'
        with tempfile.TemporaryDirectory() as d:
            specs = []
            for lab, kls in [("a", {"x": 0.5, "overall": 0.5}), ("b", {"overall": 0.25})]:
                p = os.path.join(d, lab + ".json")
                r = rep(kls, "pass")
                del r["verdict"]
                json.dump(r, open(p, "w"))
                specs.append(f"{lab}={p}")
            t = table(specs).split("\n")
            self.assertEqual([ln.split()[0] for ln in t[2:]], ["x", "overall", "verdict"])
            self.assertIn("-", t[2].split("|")[2])  # b has no x set
            self.assertIn("a: ?", t[-1])
            self.assertIn("b: ?", t[-1])

    def test_empty_specs(self):
        t = table([]).split("\n")
        self.assertEqual(len(t), 3)  # header + rule + empty verdict line
        self.assertEqual(t[-1], "verdict  ")


if __name__ == "__main__":
    unittest.main()
