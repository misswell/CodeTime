#!/usr/bin/env python3
"""Unit checks for the timing and integrity of V3 disk evidence."""

import copy
import json
import unittest

from check_v3_performance import (
    DISK_COMPONENTS,
    DISK_RESOURCES,
    disk_high_water,
    validate_disk_timing,
)


class DiskEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.samples = []
        self.disk = []
        self.phases = []
        for name in ("first", "incremental"):
            sizes = {resource: dict.fromkeys(DISK_COMPONENTS, 0) for resource in DISK_RESOURCES}
            for resource in ("persistentMain", "persistentTotal", "scanMain", "scratchTotal"):
                sizes[resource] = {"logicalBytes": 4_096, "physicalBytes": 4_096}
            samples = [
                {"run": name, "timestampNanoseconds": 10 + index * 100_000_000,
                 "durationNanoseconds": 50, "volumeAvailableBytes": 1_000_000, "packPayloadBytes": 0,
                 "bytes": copy.deepcopy(sizes)}
                for index in range(21)
            ]
            self.samples.extend(samples)
            self.phases.append({"run": name, "peakPackPayloadBytes": 0})
            self.disk.append({
                "run": name, "nominalIntervalMilliseconds": 100, "actualSampleCount": len(samples),
                "monitoringStartTime": 0, "monitoringEndTime": 2_000_000_060,
                "maxObservedIntervalMilliseconds": 100, "averageObservedIntervalMilliseconds": 100,
                "p95ObservedIntervalMilliseconds": 100, "maxSampleDurationMilliseconds": 0.00005,
                "samplingCoverage": 1.0, "errno": None, "packPayloadBytes": 0, "packPayloadEndBytes": 0,
                "spoolPayloadBytes": 0,
                "volumeGrowthBytes": 0, "resources": {
                    resource: {"peak": size, "end": size, "current": size} for resource, size in sizes.items()
                },
            })

    def validate(self):
        text = "\n".join(
            [f"V3PERF_DISK_SAMPLE {json.dumps(row)}" for row in self.samples]
            + [f"V3PERF_DISK {json.dumps(row)}" for row in self.disk]
        )
        backup = {"backupSeconds": 2.0, "secondSeconds": 2.0, "peakSpoolPayloadBytes": 0}
        return disk_high_water(text, 1_000_000, backup, self.phases)

    def test_raw_recording_matches_summary(self):
        self.assertEqual(len(self.validate()), 2)

    def test_rejects_false_summaries_and_missing_measurements(self):
        self.disk[0]["actualSampleCount"] += 1
        with self.assertRaisesRegex(ValueError, "sample count"):
            self.validate()
        self.disk[0]["actualSampleCount"] -= 1
        self.disk[0]["p95ObservedIntervalMilliseconds"] = 20
        with self.assertRaisesRegex(ValueError, "raw samples"):
            self.validate()
        self.disk[0]["p95ObservedIntervalMilliseconds"] = 100
        del self.samples[1]["bytes"]["persistentSHM"]
        with self.assertRaisesRegex(ValueError, "missing required"):
            self.validate()

    def test_rejects_gap_even_with_more_samples_than_expected(self):
        self.samples[6]["timestampNanoseconds"] += 501_000_000
        retimed = sorted(self.samples[:21], key=lambda row: row["timestampNanoseconds"])
        retimed[7:] = [{**row, "timestampNanoseconds": row["timestampNanoseconds"] + 600_000_000}
                       for row in retimed[7:]]
        self.disk[0]["monitoringEndTime"] += 600_000_000
        with self.assertRaisesRegex(ValueError, "INVALID disk sampling"):
            validate_disk_timing(self.disk[0], retimed, 2.6)

    def test_rejects_peak_that_differs_from_samples(self):
        self.disk[0]["resources"]["persistentMain"]["peak"] = {"logicalBytes": 2, "physicalBytes": 2}
        with self.assertRaisesRegex(ValueError, "differs from raw evidence"):
            self.validate()


if __name__ == "__main__":
    unittest.main()
