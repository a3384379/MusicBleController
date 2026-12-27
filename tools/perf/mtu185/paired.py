#!/usr/bin/env python3
"""Validate complete paired lyric CPU fixtures. No hardware qualification."""
import argparse
from collections import defaultdict
import json
import math
import re
from pathlib import Path
import statistics

PARTS = {185: 360, 192: 240, 247: 120, 517: 120}
ROUNDS = 30
IOS_MARKER = "BENCH_KARAOKE "


def positive(x):
    return type(x) in (int, float) and math.isfinite(x) and x > 0


def compare(rows):
    result = {}
    for variant in ("previous", "current"):
        durations = sorted(rows[n, variant] for n in range(ROUNDS))
        result[variant] = {"medianMs": statistics.median(durations),
                           "p95Ms": durations[math.ceil(ROUNDS * .95) - 1]}
    result["fasterPairs"] = sum(rows[n, "current"] < rows[n, "previous"] for n in range(ROUNDS))
    return result


def summarize(kind, lines):
    pairs = defaultdict(dict)
    cpu_pairs = defaultdict(dict)
    with_cpu = None
    checksums = set()
    for line in lines:
        if kind == "ios-lyrics":
            if IOS_MARKER not in line:
                continue
            line = line.partition(IOS_MARKER)[2]
        row = json.loads(line)
        if not isinstance(row, dict):
            raise ValueError("expected an object")
        n = row.get("round")
        if type(n) is not int or n not in range(ROUNDS):
            raise ValueError("invalid round")
        group = kind
        if kind == "ios-lyrics":
            if (row.get("ticks") != 4000 or type(row["ticks"]) is not int or
                    not positive(row.get("checksum"))):
                raise ValueError("invalid iOS workload or checksum")
            checksums.add(row["checksum"])
            values = {"previous": row.get("beforeNs"), "current": row.get("afterNs")}
        else:
            if kind == "prepare":
                group = row.get("mtu")
                if (type(group) is not int or group not in PARTS or type(row.get("parts")) is not int or
                        row["parts"] != PARTS[group]):
                    raise ValueError("invalid preparation workload")
                metric = "encodeMs"
            elif kind == "android-lyrics":
                if (row.get("ticks") != 4500 or row.get("lines") != 300 or type(row["ticks"]) is not int or
                        type(row["lines"]) is not int or not isinstance(row.get("checksum"), str) or
                        not re.fullmatch(r"-?[0-9]+", row["checksum"])):
                    raise ValueError("invalid Android workload or checksum")
                checksums.add(row["checksum"])
                metric = "elapsedMs"
            else:
                raise ValueError("unknown fixture")
            values = {row.get("variant"): row.get(metric)}
            # Retain older wall-only fixtures, but don't combine them with
            # thread measurements or silently substitute elapsed duration.
            if with_cpu is None:
                with_cpu = "threadCpuNs" in row
            if with_cpu != ("threadCpuNs" in row):
                raise ValueError("inconsistent thread CPU coverage")
            if with_cpu:
                cpu_ns = row["threadCpuNs"]
                if type(cpu_ns) is not int or cpu_ns <= 0:
                    raise ValueError("invalid thread CPU duration")
                cpu_pairs[group][n, row.get("variant")] = cpu_ns / 1e6
        for variant, duration in values.items():
            key = (n, variant)
            if (variant not in {"previous", "current"} or not positive(duration) or
                    key in pairs[group] or (kind == "ios-lyrics" and type(duration) is not int)):
                raise ValueError("invalid or duplicate measurement")
            pairs[group][key] = duration / 1e6 if kind == "ios-lyrics" else duration
    if set(pairs) != (set(PARTS) if kind == "prepare" else {kind}):
        raise ValueError("missing benchmark group")
    if kind != "prepare" and len(checksums) != 1:
        raise ValueError("inconsistent highlight checksum")
    summaries = []
    for group, rows in sorted(pairs.items()):
        if len(rows) != 2 * ROUNDS:
            raise ValueError(f"incomplete pairs for {group}")
        record = {"group": group, "pairs": ROUNDS, **compare(rows)}
        if with_cpu:
            record["threadCpu"] = compare(cpu_pairs[group])
        summaries.append(record)
    return {"kind": kind, "workload": "CPU only", "groups": summaries}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kind", choices=["prepare", "android-lyrics", "ios-lyrics"])
    parser.add_argument("inputs", type=Path, nargs="+")
    args = parser.parse_args()
    inputs = (line for path in args.inputs for line in path.read_text(errors="replace").splitlines())
    print(json.dumps(summarize(args.kind, inputs), indent=2, allow_nan=False))
