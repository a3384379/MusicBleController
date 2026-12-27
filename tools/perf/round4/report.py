"""Aggregate paired runs. Failures stay in the denominator, gaps are reported separately."""
import argparse
import json
import math
from collections import defaultdict
from pathlib import Path


PREPARATION_MTUS = (185, 247, 517)


def summarize(rows, expected=30):
    if type(expected) is not int or expected < 1:
        raise ValueError("expected must be positive")
    groups = defaultdict(dict)
    for row in rows:
        key = (row["device"], row["scenario"], row["mtu"], row["build"])
        index = row["sequence"]
        if row["build"] not in ("baseline", "candidate"):
            raise ValueError(f"unrecognized build {row['build']}")
        if type(index) is not int or index in groups[key] or not 0 <= index < expected:
            raise ValueError(f"duplicate or invalid observation {key} {index}")
        groups[key][index] = row
    if not groups:
        raise ValueError("no observations")
    for device, scenario, mtu, _ in list(groups):
        # Both legs can disappear together if instrumentation ended between MTUs.
        required = PREPARATION_MTUS if scenario == "secondary_prepare_120x24" else (mtu,)
        if mtu not in required:
            raise ValueError(f"unexpected MTU {mtu}")
        for size in required:
            for version in ("baseline", "candidate"):
                groups.setdefault((device, scenario, size, version), {})
    results = []
    for (device, scenario, mtu, build), samples in sorted(groups.items()):
        valid = [row for row in samples.values() if not row["error"]
                 and type(row["completeMs"]) in (int, float)
                 and math.isfinite(row["completeMs"]) and row["completeMs"] >= 0]
        values = sorted(row["completeMs"] for row in valid)
        def percentile(p):
            return values[math.ceil(len(values) * p) - 1] if values else None
        results.append(dict(device=device, scenario=scenario, mtu=mtu, build=build,
                            samples=len(samples), missing=expected - len(samples),
                            failures=len(samples) - len(valid),
                            timeoutRate=sum("timeout" in str(r["error"]).lower() for r in samples.values()) / expected,
                            p50=percentile(0.50), p95=percentile(0.95)))
    baselines = {(r["device"], r["scenario"], r["mtu"]): r for r in results if r["build"] == "baseline"}
    for row in results:
        if row["build"] != "candidate":
            continue
        baseline = baselines[row["device"], row["scenario"], row["mtu"]]
        comparable = not any(r["failures"] or r["missing"] for r in (row, baseline)) and baseline["p95"]
        row["p95ChangePercent"] = (row["p95"] / baseline["p95"] - 1) * 100 if comparable else None
        row["rerunRecommended"] = bool(comparable and row["p95"] > baseline["p95"] * 1.10)
    return results


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("file", type=Path)
    parser.add_argument("--expected", type=int, default=30)
    args = parser.parse_args()
    results = summarize(map(json.loads, args.file.read_text().splitlines()), args.expected)
    print(json.dumps(results, indent=2))
    if any(r["missing"] or r["failures"] for r in results):
        raise SystemExit(1)
