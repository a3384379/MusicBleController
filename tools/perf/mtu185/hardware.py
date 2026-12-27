#!/usr/bin/env python3
"""Offline hardware evidence gate. Never operate a phone just to validate a report."""
import argparse
from collections import defaultdict
import itertools
import json
from pathlib import Path
import subprocess
import sys

from report import numeric, percentile


DEADLINES = {"legacyAndroid": 6000, "iOS": 10000, "Android": 15000}
SCENARIOS = {"next": 30, "previous": 30, "fast": 100}
ERRORS = ("timeouts", "retries", "disconnects", "falseReconnects", "wrongLyrics",
          "duplicateControls", "writeTimeouts", "overlap")
WORKLOAD = {"translation", "maintenance", "history", "artwork", "control", "A-B-A"}
ROLLBACK = ["OFF", "WINDOW", "TARGET", "OFF"]


def evaluate(rows, evidence):
    groups = defaultdict(list)
    seen = set()
    errors, missing, metrics = [], [], []
    build = evidence.get("build")
    if not isinstance(build, str) or not build.strip():
        missing.append("build")
    for n, row in enumerate(rows, 1):
        try:
            if not isinstance(row, dict):
                raise ValueError("invalid record")
            key = tuple(row[k] for k in ("receiver", "negotiatedMtu", "peers", "profile", "policy"))
            receiver, mtu, peers, profile, policy = key
            if (receiver not in DEADLINES or mtu not in (185, 247, 517) or peers not in (1, 2)
                    or type(peers) is not int or profile not in ("cold", "hot")
                    or policy not in ROLLBACK or row["build"] != build
                    or row["mode"] != "translation" or row["physical"] is not True):
                raise ValueError("wrong fixture or build")
            sample = row["sampleId"]
            if not isinstance(sample, str) or not sample.strip() or sample in seen:
                raise ValueError("missing or duplicate sampleId")
            seen.add(sample)
            if row["clockTrusted"] is not True or row["correctDisplay"] is not True:
                raise ValueError("clock or display unverified")
            if any(type(row[k]) is not int or row[k] != 0 for k in ERRORS):
                raise ValueError("transport or correctness failure")
            first, gap, publish, ui, history, main = [row[k] for k in
                ("firstMs", "maxProgressGapMs", "publishMs", "uiMs", "historyMs", "mainLyricsMs")]
            if (not all(numeric(x) and x > 0 for x in (first, gap, publish, ui, history, main))
                    or not first <= publish <= ui or first >= 3000 or gap >= 3000
                    or ui >= DEADLINES[receiver]):
                raise ValueError("invalid timeline or deadline exceeded")
            groups[key].append((publish, ui, history, main))
        except (TypeError, KeyError, ValueError, OverflowError) as exc:
            errors.append(f"row {n}: {exc}")
    keys = itertools.product(DEADLINES, (185, 247, 517), (1, 2), ("cold", "hot"))
    for condition in keys:
        baseline = None
        for mode in ROLLBACK[:3]:
            key = condition + (mode,)
            values = groups[key]
            if len(values) < 30:
                missing.append(f"{key}: {len(values)}/30")
            if not values:
                continue
            times = [percentile(list(column), 95) for column in zip(*values)]
            metrics.append(dict(group=key, count=len(values), publishP95=times[0], uiP95=times[1],
                                historyP95=times[2], mainLyricsP95=times[3]))
            if mode == "OFF":
                baseline = times
            elif baseline:
                compare = [2, 3] if condition[1] == 185 else [1, 2, 3]
                if any(times[j] > baseline[j]*1.10 for j in compare):
                    errors.append(f"{key}: repeat baseline comparison")
            if condition[1] == 185 and mode == "TARGET" and times[1] > 8000:
                errors.append(f"{key}: UI p95 > 8s")
    for name, runs in SCENARIOS.items():
        result = evidence.get(name) or {}
        if not isinstance(result, dict) or result.get("runs") != runs or result.get("overall") != "PASS":
            missing.append(name)
    for field, count in (("sonyQuick", 8), ("iosQuick", 6)):
        if evidence.get(field) != count:
            missing.append(field)
    if (not numeric(evidence.get("concurrentSeconds")) or evidence["concurrentSeconds"] < 1800 or
            not WORKLOAD.issubset(evidence.get("workload") or []) or evidence.get("stabilityClean") is not True):
        missing.append("concurrent 30 minutes")
    if (evidence.get("transitions") != ROLLBACK or
            any(evidence.get(k) is not True for k in
                ("midTransferOff", "singleControl", "resumedWithoutRestart", "coldOnReconnect", "breakerVerified"))):
        missing.append("live rollback")
    return dict(status="FAIL" if errors else "INCOMPLETE" if missing else "PASS",
                errors=errors, missing=missing, metrics=metrics, samples=len(rows))


def load(root):
    metadata = root / "hardware.json"
    evidence = json.loads(metadata.read_text()) if metadata.exists() else {}
    transfers = root / "transfers.jsonl"
    rows = [json.loads(line) for line in transfers.read_text().splitlines()] if transfers.exists() else []
    for scenario in SCENARIOS:
        evidence.pop(scenario, None)
        path = root / scenario
        if (path / "report.json").exists() and (path / "acceptance.json").exists():
            report = json.loads((path / "report.json").read_text())["scenario"]
            result = json.loads((path / "acceptance.json").read_text())
            if report["mode"] == result["mode"] == scenario:
                evidence[scenario] = dict(runs=report["runs"], overall=result["overall"])
    return evaluate(rows, evidence)


def run_v4(root, sony, iphone, builds):
    if (not sony or sony.startswith("emulator-") or not iphone or not builds or not builds.is_file()
            or not root.is_dir() or any((root / s).exists() for s in SCENARIOS)):
        raise ValueError("fresh output, physical IDs and installed builds required")
    if subprocess.check_output(["adb","-s",sony,"get-state"], text=True).strip() != "device":
        raise ValueError("Sony not connected")
    if subprocess.check_output(["adb","-s",sony,"shell","getprop","ro.kernel.qemu"], text=True).strip() == "1":
        raise ValueError("emulator rejected")
    script = Path(__file__).resolve().parents[2] / "smoke/realtime_latency_v4_test.sh"
    for name, count in SCENARIOS.items():
        args = {"next": [], "previous": ["--previous"], "fast": ["--fast-switch"]}[name]
        subprocess.run(["bash", script, "--android-device", sony, "--ios-device", iphone,
                        "--installed-builds", builds, "--runs", str(count), "--output", root / name,
                        "--json", *args], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("--run-v4", action="store_true", help="send playback commands to dedicated test devices")
    parser.add_argument("--sony")
    parser.add_argument("--iphone")
    parser.add_argument("--builds", type=Path)
    args = parser.parse_args()
    if args.run_v4:
        run_v4(args.root, args.sony, args.iphone, args.builds)
    outcome = load(args.root)
    print(json.dumps(outcome, indent=2))
    sys.exit({"FAIL":1, "INCOMPLETE":2, "PASS":0}[outcome["status"]])
