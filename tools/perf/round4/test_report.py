import unittest
from pathlib import Path
from report import summarize


class Round4Tests(unittest.TestCase):
    def test_missing_pair_failures_and_percentiles(self):
        rows = [dict(device="fixture", scenario="test", mtu=185, build="candidate",
                     sequence=i, completeMs=i, error="timeout" if i == 2 else "") for i in range(3)]
        baseline, candidate = summarize(rows, 4)
        self.assertEqual(4, baseline["missing"])
        self.assertEqual((1, 1, .25, 1), tuple(candidate[k] for k in ["missing", "failures", "timeoutRate", "p95"]))
        with self.assertRaises(ValueError):
            summarize(rows + rows)

    def test_entire_missing_mtu_and_nonfinite_measurements(self):
        rows = [dict(device="avd", scenario="secondary_prepare_120x24", mtu=mtu,
                     build=version, sequence=0, completeMs=cost, error="")
                for mtu in (185, 517) for version, cost in (("baseline", 10), ("candidate", 12))]
        rows[-1]["completeMs"] = float("nan")
        result = summarize(rows, 1)
        self.assertEqual(len(result), 6)
        self.assertTrue(result[1]["rerunRecommended"])
        self.assertEqual([r["missing"] for r in result], [0, 0, 1, 1, 0, 0])
        self.assertEqual(result[-1]["failures"], 1)
        self.assertIsNone(result[-1]["p95ChangePercent"])
        with self.assertRaises(ValueError):
            summarize([dict(rows[0], sequence=0.5)], 1)

    def test_single_wire_fixture(self):
        here = Path(__file__).resolve().parent
        wire = (here / "head185.jsonl").read_text().strip()
        for name in ("HistoryPacketizerTest.kt", "ControllerHistoryRegressionTest.kt", "PerformanceStabilityTests.swift"):
            source = next(here.parents[2].rglob(name))
            self.assertIn(wire, source.read_text())
        self.assertTrue(all(len(line.encode()) <= 182 for line in wire.splitlines()))
