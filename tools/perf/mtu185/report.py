#!/usr/bin/env python3
"""Validate complete Android queue runs. A short sample can never qualify a build."""
import argparse
from collections import defaultdict
import itertools
import json
import math
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

CELLS = tuple(itertools.product(("cold", "hot"), (0, 8, 20), ("OFF", "WINDOW", "TARGET")))


def percentile(values, rank):
    return sorted(values)[math.ceil(len(values)*rank/100)-1] if values else None


def numeric(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


TIMING_FIELDS = ("maxRttMs", "maxEntryMs", "maxDispatchMs", "backoffFrame", "backoffEntryMs",
                 "backoffDispatchMs", "plannedMs", "lateMs", "quietMs")


def validate_timing(row):
    # Historical fixtures have no split. Never infer missing fields as zero.
    if not any(key in row for key in (*TIMING_FIELDS, "breakerAtStart")):
        return
    started = row.get("breakerAtStart")
    if type(started) is not bool or any(type(row.get(k)) is not int or row[k] < 0 for k in TIMING_FIELDS):
        raise ValueError("invalid timing diagnostics")
    rtt, entry, dispatch = (row[k] for k in TIMING_FIELDS[:3])
    frame, radio, queue = (row[k] for k in TIMING_FIELDS[3:6])
    if (not max(entry, dispatch) <= rtt <= entry + dispatch or
            not 0 <= frame <= row["packets"] or radio > entry or queue > dispatch or radio + queue > rtt):
        raise ValueError("inconsistent timing diagnostics")
    if (row["breaker"] != bool(frame) or (not frame and radio + queue) or
            (started and (frame != 1 or row["profile"] == "cold")) or
            (frame and row["policy"] == "OFF") or
            (frame and not started and radio + queue < 60) or
            (not frame and row["policy"] != "OFF" and rtt >= 60)):
        raise ValueError("inconsistent breaker transition")


def validate(row):
    for key, expected in dict(mtu=185, mode="translation", packets=362, bytes=63620,
                              overlap=0, controls=1, verifiedLines=120, retries=0,
                              historyIndex=363).items():
        if type(row.get(key)) is not type(expected) or row[key] != expected:
            raise ValueError("invalid " + key)
    if type(row.get("breaker")) is not bool:
        raise ValueError("missing breaker state")
    validate_timing(row)
    if type(row.get("controlIndex")) is not int or not 6 <= row["controlIndex"] <= 10:
        raise ValueError("control preemption")
    gaps = row.get("intervalsUs")
    if not isinstance(gaps, list) or len(gaps) != 361 or not all(numeric(g) for g in gaps):
        raise ValueError("invalid intervals")
    if not all(numeric(row.get(k)) for k in ("firstToEndMs", "controlWaitMs")):
        raise ValueError("invalid duration")
    span = row["firstToEndMs"]
    if not span or abs(sum(gaps)/1000-span) > 0.362 or row["controlWaitMs"] > span:
        raise ValueError("invalid span")


def summarize(lines, sample=False):
    rows = defaultdict(dict)
    errors = []
    identity = None
    with_timing = None
    for line_no, line in enumerate(lines, 1):
        try:
            row = json.loads(line)
            if not isinstance(row, dict) or row.get("run") != ("sample" if sample else "full"):
                raise ValueError("wrong run type")
            key = row["profile"], row["injectedMs"], row["policy"]
            n = row["round"]
            if (key not in CELLS or type(key[1]) is not int or type(n) is not int or
                    n not in ([-1, 0] if sample and key[0] == "hot" else [0] if sample else range(-3, 30))):
                raise ValueError("unexpected cell or round")
            current = row["build"], row["device"], row["mtu"], row["mode"]
            if not all(isinstance(x, str) and x.strip() for x in current[:2]):
                raise ValueError("missing identity")
            if identity is None:
                identity = current
            if identity != current or current[2:] != (185, "translation"):
                raise ValueError("mixed or unsupported run")
            if n in rows[key]:
                raise ValueError("duplicate sample")
            rows[key][n] = {"result": "invalid"}
            if row.get("result") != "ok":
                rows[key][n] = {"result": "timeout" if row.get("result") == "timeout" else "failed"}
                raise ValueError(str(row.get("reason", "transfer failed")))
            validate(row)
            if with_timing is None:
                with_timing = "breakerAtStart" in row
            if with_timing != ("breakerAtStart" in row):
                raise ValueError("inconsistent diagnostic coverage")
            rows[key][n] = row
        except (ValueError, KeyError, TypeError, OverflowError) as exc:
            errors.append(f"line {line_no}: {exc}")
    cells = []
    baselines = {}
    warnings = []
    for key in CELLS:
        entries = rows[key]
        expected = 1 if sample else 30
        preheat = int(key[0] == "hot") if sample else 3
        missing = expected - sum(n >= 0 for n in entries)
        warm_missing = preheat - sum(n < 0 for n in entries)
        if missing or warm_missing:
            errors.append(f"{key}: missing {missing} runs, {warm_missing} warmups")
        if with_timing and key[0] == "hot":
            # A hot cell owns a single link, including warmups. Once tripped,
            # its protection cannot spontaneously reset until the link ends.
            previous = False
            for n, trial in sorted(entries.items()):
                if trial["result"] != "ok":
                    previous = None
                    continue
                if previous is not None and previous != trial["breakerAtStart"]:
                    errors.append(f"{key} round {n}: broken hot-link breaker continuity")
                previous = trial["breaker"]
        measured = [v for n, v in entries.items() if n >= 0]
        good = [v for v in measured if v["result"] == "ok"]
        timeouts = sum(v["result"] == "timeout" for v in measured)
        spans = [v["firstToEndMs"] for v in good]
        cell = dict(profile=key[0], injectedMs=key[1], policy=key[2], expected=expected,
                    warmupMissing=warm_missing, missing=missing, successful=len(good),
                    breakerCount=sum(v["breaker"] for v in good),
                    failed=len(measured)-len(good), timeouts=timeouts, timeoutRate=timeouts/expected,
                    nonSuccessRate=1-len(good)/expected, p50Ms=percentile(spans, 50),
                    p95Ms=percentile(spans, 95), controlP95Ms=percentile([v["controlWaitMs"] for v in good], 95))
        if with_timing and good:
            cell["timing"] = {
                "newTrips": sum(v["breaker"] and not v["breakerAtStart"] for v in good),
                "inheritedTrips": sum(v["breakerAtStart"] for v in good),
                **{k: max(v[k] for v in good) for k in TIMING_FIELDS[:3]},
                **{k + "P95": percentile([v[k] for v in good], 95) for k in TIMING_FIELDS[6:]},
            }
        for limit in (6000, 10000, 15000):
            cell[f"atOrAbove{limit}Ms"] = sum(s >= limit for s in spans)
        warm_trips = sum(n < 0 and v["result"] == "ok" and v["breaker"] for n, v in entries.items())
        cell["warmupBreakerCount"] = warm_trips
        if cell["breakerCount"] or warm_trips:
            warnings.append(f"{key} breaker active; investigate before rollout")
        if key[-1] == "OFF":
            baselines[key[:2]] = cell
        elif not sample and len(good) == expected and baselines[key[:2]]["successful"] == expected:
            for metric in ("p95Ms", "controlP95Ms"):
                if cell[metric] > 1.1 * baselines[key[:2]][metric]:
                    warnings.append(f"{key} {metric}: independent rerun required")
        cells.append(cell)
    return dict(identity=identity, run="sample" if sample else "full", errors=errors,
                complete=not errors, rerun=warnings, cells=cells,
                qualifiedQueueRun=not sample and not errors and not warnings)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("raw", type=Path)
    parser.add_argument("--sample", action="store_true")
    parser.add_argument("--xml", type=Path)
    args = parser.parse_args()
    with args.raw.open(errors="replace") as source:
        result = summarize(source, args.sample)
    print(json.dumps(result, indent=2, ensure_ascii=False))
    if args.xml:
        suite = ET.Element("testsuite", name="mtu185", tests="1", failures=str(int(not result["complete"])))
        case = ET.SubElement(suite, "testcase", classname="SecondaryQueueBenchmark", name=result["run"])
        if result["errors"]:
            ET.SubElement(case, "failure").text = "\n".join(result["errors"])
        ET.ElementTree(suite).write(args.xml, encoding="utf-8")
    for warning in result["rerun"]:
        print("::warning::" + warning, file=sys.stderr)
    return 0 if result["complete"] else 1


if __name__ == "__main__":
    sys.exit(main())
