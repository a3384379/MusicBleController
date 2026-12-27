import json
from pathlib import Path
import unittest

import report


def fixture(key, n, run="full"):
    duration = (n+4)*361
    return dict(profile=key[0], injectedMs=key[1], policy=key[2], round=n, run=run,
                result="ok", mode="translation", mtu=185, build="test", device="isolated",
                packets=362, controls=1, controlIndex=6, historyIndex=363, bytes=63620, breaker=False,
                overlap=0, retries=0, verifiedLines=120, firstToEndMs=duration,
                controlWaitMs=30, intervalsUs=[(n+4)*1000]*361)


class ValidationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows = [json.dumps(fixture(key, n)) for key in report.CELLS for n in range(-3, 30)]

    def test_all_groups_and_nearest_rank(self):
        result = report.summarize(self.rows)
        self.assertTrue(result["qualifiedQueueRun"], result["errors"])
        self.assertEqual(18, len(result["cells"]))
        self.assertEqual(32*361, result["cells"][0]["p95Ms"])
        self.assertEqual(18*361, result["cells"][0]["p50Ms"])

    def test_incomplete_duplicate_or_bad_build(self):
        for rows in ([], self.rows[33:], self.rows[1:], self.rows + self.rows[:1],
                     self.rows + ["{bad"], self.rows[:-1]+[self.rows[-1].replace("isolated", "new")]):
            self.assertFalse(report.summarize(rows)["complete"])

    def test_failure_in_denominator_and_no_null_defaults(self):
        rows = self.rows[:-2]+[json.dumps(dict(json.loads(self.rows[-1]), result="timeout", reason="packet"))]
        result = report.summarize(rows)
        cell = result["cells"][-1]
        self.assertEqual((28, 1, 1, 1/30), tuple(cell[k] for k in ("successful","failed","missing","timeoutRate")))
        self.assertFalse(result["complete"])

    def test_timing_requires_consistent_components_and_breaker(self):
        row = dict(fixture(("hot", 8, "TARGET"), 1), breakerAtStart=False,
                   maxEntryMs=18, maxDispatchMs=55, maxRttMs=63, plannedMs=4, lateMs=1,
                   quietMs=23, breaker=True, backoffFrame=7, backoffEntryMs=8, backoffDispatchMs=55)
        report.validate(row)
        report.validate(dict(row, breakerAtStart=True, backoffFrame=1, backoffDispatchMs=0))
        for key, value in dict(maxEntryMs=70, maxRttMs=74, maxDispatchMs=54,
                               plannedMs=-2, lateMs=True, breakerAtStart=True, breaker=False,
                               backoffFrame=363, backoffEntryMs=1, policy="OFF").items():
            with self.subTest(key=key), self.assertRaises(ValueError):
                report.validate(dict(row, **{key: value}))
        del row["lateMs"]
        with self.assertRaises(ValueError):
            report.validate(row)

    def test_breaker_must_persist_on_one_hot_link_including_warmups(self):
        rows = [dict(json.loads(raw), **{key: 0 for key in report.TIMING_FIELDS}, breakerAtStart=False)
                for raw in self.rows]
        def summary():
            return report.summarize(map(json.dumps, rows))
        hot = rows[-33:]
        hot[0].update(breaker=True, backoffFrame=8, maxEntryMs=63, maxRttMs=63, backoffEntryMs=63)
        for item in hot[1:]:
            item.update(breakerAtStart=True, breaker=True, backoffFrame=1)
        result = summary()
        self.assertTrue(result["complete"], result["errors"])
        self.assertFalse(result["qualifiedQueueRun"])
        self.assertEqual(30, result["cells"][-1]["timing"]["inheritedTrips"])
        self.assertEqual(3, result["cells"][-1]["warmupBreakerCount"])
        hot[-1].update(breakerAtStart=False, breaker=False, backoffFrame=0)
        self.assertIn("continuity", str(summary()["errors"]))
        hot[0].update(breakerAtStart=True, backoffFrame=1)
        self.assertGreaterEqual(str(summary()["errors"]).count("continuity"), 2)

    def test_cold_warmup_trip_is_visible_and_cannot_qualify(self):
        rows = self.rows[:]
        rows[33] = json.dumps(dict(json.loads(rows[33]), breaker=True))
        result = report.summarize(rows)
        self.assertTrue(result["complete"])
        self.assertFalse(result["qualifiedQueueRun"])
        self.assertEqual(1, result["cells"][1]["warmupBreakerCount"])

    def test_corruption_rejected(self):
        for key, value in dict(packets=361, bytes=0, firstToEndMs=None, controlWaitMs=float("nan"),
                               intervalsUs=[1]*360+[-2], controls=2, overlap=1, controlIndex=11,
                               verifiedLines=0, retries=1, breaker=None, historyIndex=12).items():
            with self.subTest(key=key), self.assertRaises(ValueError):
                report.validate(dict(fixture(report.CELLS[0],0), **{key:value}))

    def test_rerun_and_short_runs_never_qualify(self):
        rows = [json.dumps(dict(json.loads(r), controlWaitMs=40)) if '"WINDOW"' in r else r
                for r in self.rows]
        self.assertTrue(report.summarize(rows)["rerun"])
        samples = [json.dumps(fixture(key,n,"sample")) for key in report.CELLS
                   for n in ([-1,0] if key[0]=="hot" else [0])]
        result = report.summarize(samples, True)
        self.assertTrue(result["complete"])
        self.assertFalse(result["qualifiedQueueRun"])
        self.assertFalse(report.summarize(samples)["complete"])

    def test_identical_receiver_vectors(self):
        root = Path(__file__).resolve().parents[3]
        pieces = ["在海边看星空在海边看", "星空在海边看星空在海", "边看星空"]
        self.assertEqual("在海边看星空"*4, "".join(pieces))
        for path in ["ControllerApp/src/androidTest/java/com/example/controllerapp/ControllerRepositoryProtocolTest.kt",
                     "IOSBleFeasibility/IOSBleFeasibilityTests/PerformanceStabilityTests.swift"]:
            text = (root / path).read_text()
            self.assertTrue(all(f'"{piece}"' in text for piece in pieces))
            self.assertIn("2, 2, 1, 0", text.replace("2,2,1,0","2, 2, 1, 0"))
