import json
import unittest

import paired


class PairedTests(unittest.TestCase):
    def setUp(self):
        self.android = [dict(variant=variant, round=n, lines=300, ticks=4500,
                             elapsedMs=(n + 1) * denominator, checksum="-31")
                        for n in range(30) for variant, denominator in (("previous", 2), ("current", 1))]
        self.ios = [dict(round=n, beforeNs=(n+1)*2000000, afterNs=(n+1)*1000000,
                         checksum=2900.0, ticks=4000) for n in range(30)]

    def test_exact_pairing_nearest_rank_and_log_extraction(self):
        android = paired.summarize("android-lyrics", map(json.dumps, reversed(self.android)))
        ios = paired.summarize("ios-lyrics", ["noise"] + ["log " + paired.IOS_MARKER + json.dumps(r)
                                                         for r in self.ios])
        for result in (ios, android):
            cell = result["groups"][0]
            self.assertEqual(30, cell["fasterPairs"])
            self.assertEqual(31, cell["previous"]["medianMs"])
            self.assertEqual(29, cell["current"]["p95Ms"])

    def test_all_preparation_mtus_required_with_fixed_packet_counts(self):
        rows = [dict(round=r["round"], variant=r["variant"], encodeMs=r["elapsedMs"],
                     mtu=mtu, parts=parts) for mtu, parts in paired.PARTS.items() for r in self.android]
        self.assertEqual(4, len(paired.summarize("prepare", map(json.dumps, rows))["groups"]))
        for bad in (rows[60:], rows + rows[:1], [dict(rows[0], parts=1)] + rows[1:]):
            with self.assertRaises(ValueError):
                paired.summarize("prepare", map(json.dumps, bad))

    def test_thread_cpu_is_independent_of_elapsed_and_requires_whole_run(self):
        rows = [dict(row, threadCpuNs=(1 if row["variant"] == "previous" else 2) * 1_000_000)
                for row in self.android]
        group = paired.summarize("android-lyrics", map(json.dumps, rows))["groups"][0]
        self.assertEqual(30, group["fasterPairs"])
        self.assertEqual(0, group["threadCpu"]["fasterPairs"])
        self.assertEqual(2, group["threadCpu"]["current"]["p95Ms"])
        legacy = paired.summarize("android-lyrics", map(json.dumps, self.android))
        self.assertNotIn("threadCpu", legacy["groups"][0])
        for bad in (rows[:1] + self.android[1:], self.android[:1] + rows[1:],
                    *([dict(rows[0], threadCpuNs=v)] + rows[1:] for v in (1.5, True, 0, -1, None))):
            with self.assertRaises(ValueError):
                paired.summarize("android-lyrics", map(json.dumps, bad))

    def test_cpu_samples_do_not_leak_between_mtus(self):
        rows = [dict(round=r["round"], variant=r["variant"], encodeMs=r["elapsedMs"],
                     mtu=mtu, parts=parts, threadCpuNs=mtu * 1_000)
                for mtu, parts in paired.PARTS.items() for r in self.android]
        result = paired.summarize("prepare", map(json.dumps, rows))
        for group in result["groups"]:
            self.assertEqual(group["group"] / 1000, group["threadCpu"]["current"]["medianMs"])

    def test_fail_closed_on_partial_or_corrupt_data(self):
        for key, value in (("elapsedMs", float("nan")), ("elapsedMs", 0), ("ticks", True),
                           ("lines", 299), ("checksum", "--31"), ("checksum", "32"),
                           ("round", True), ("variant", "new")):
            bad = [dict(self.android[0], **{key: value})] + self.android[1:]
            with self.subTest(key=key), self.assertRaises(ValueError):
                paired.summarize("android-lyrics", map(json.dumps, bad))
        for rows in (self.ios[1:], self.ios + self.ios[:1], [dict(self.ios[0], afterNs=-1)] + self.ios[1:],
                     [dict(self.ios[0], checksum=1.0)] + self.ios[1:]):
            with self.assertRaises(ValueError):
                paired.summarize("ios-lyrics", [paired.IOS_MARKER + json.dumps(r) for r in rows])
