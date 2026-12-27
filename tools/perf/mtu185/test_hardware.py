import itertools
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import hardware


def fixture():
    rows = []
    for receiver, mtu, peers, profile, policy in itertools.product(
            hardware.DEADLINES, (185,247,517), (1,2), ("cold","hot"), hardware.ROLLBACK[:3]):
        for _ in range(30):
            rows.append(dict(receiver=receiver, negotiatedMtu=mtu, peers=peers, profile=profile, policy=policy,
                             sampleId=str(len(rows)), build="test", mode="translation", physical=True,
                             clockTrusted=True, correctDisplay=True, firstMs=500, maxProgressGapMs=150,
                             publishMs=4500, uiMs=5000, historyMs=800, mainLyricsMs=600,
                             **dict.fromkeys(hardware.ERRORS, 0)))
    evidence = dict(build="test", sonyQuick=8, iosQuick=6, concurrentSeconds=1800,
                    workload=list(hardware.WORKLOAD), stabilityClean=True, transitions=hardware.ROLLBACK,
                    midTransferOff=True, singleControl=True, resumedWithoutRestart=True,
                    coldOnReconnect=True, breakerVerified=True)
    evidence.update({k: dict(overall="PASS", runs=v) for k, v in hardware.SCENARIOS.items()})
    return rows, evidence


class HardwareTests(unittest.TestCase):
    def test_missing_or_mismatched_hardware_does_not_pass(self):
        with tempfile.TemporaryDirectory() as root:
            self.assertEqual("INCOMPLETE", hardware.load(Path(root))["status"])
        rows, meta = fixture()
        self.assertEqual("PASS", hardware.evaluate(rows,meta)["status"])
        self.assertEqual("INCOMPLETE", hardware.evaluate(rows[:-1],meta)["status"])
        self.assertEqual("FAIL", hardware.evaluate(rows + rows[:1],meta)["status"])

    def test_deadlines_trust_and_errors(self):
        rows, meta = fixture()
        for key, value in dict(uiMs=6000, firstMs=3000, maxProgressGapMs=3000,
                               retries=1, clockTrusted=False, physical=False, build="other",
                               disconnects=1, wrongLyrics=1, duplicateControls=1, timeouts=None).items():
            self.assertEqual("FAIL", hardware.evaluate([dict(rows[0], **{key:value})],meta)["status"],key)
        for k in ["fast","next","previous","transitions","concurrentSeconds","coldOnReconnect"]:
            self.assertEqual("INCOMPLETE", hardware.evaluate(rows,dict(meta, **{k:None}))["status"])

    def test_ui_and_control_group_regression(self):
        rows, meta = fixture()
        for row in rows:
            if row["receiver"] == "iOS" and row["policy"] == "TARGET":
                row["uiMs"] = 8100
                row["historyMs"] = 1200
        result = hardware.evaluate(rows,meta)
        self.assertEqual("FAIL", result["status"])
        self.assertTrue(any("8s" in x for x in result["errors"]))
        self.assertTrue(any("baseline" in x for x in result["errors"]))

    def test_v4_runner_requires_explicit_hardware_and_exact_counts(self):
        with tempfile.TemporaryDirectory() as root, patch("subprocess.run") as run, \
                patch("subprocess.check_output",side_effect=["device", "0"]):
            dest = Path(root)
            builds = dest / "builds.json"
            builds.touch()
            with self.assertRaises(ValueError):
                hardware.run_v4(dest, "emulator-5554","phone",builds)
            run.assert_not_called()
            hardware.run_v4(dest,"sony","iphone",builds)
            commands = [call.args[0] for call in run.call_args_list]
            self.assertEqual(["30","30","100"], [c[c.index("--runs")+1] for c in commands])
            self.assertIn("--previous",commands[1])
            self.assertIn("--fast-switch",commands[2])
