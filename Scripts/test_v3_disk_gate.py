#!/usr/bin/env python3
"""Unit checks for the timing and integrity of V3 disk evidence."""

import copy
import json
import math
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
        scheduling_policies = [
            {
                "lane": lane,
                "deadlineOffsetNanoseconds": 25_000_000 if lane == 0 else 12_500_000,
                "selectedPolicy": "THREAD_TIME_CONSTRAINT_POLICY",
                "timeConstraint": {
                    "policy": "THREAD_TIME_CONSTRAINT_POLICY",
                    "applied": True,
                    "kernReturn": 0,
                },
                "precedenceFallback": None,
                "timebaseResult": 0,
                "timebaseNumerator": 1,
                "timebaseDenominator": 1,
                "periodNanoseconds": 25_000_000,
                "periodMachTicks": 25_000_000,
                "computationNanoseconds": 20_000_000,
                "computationMachTicks": 20_000_000,
                "constraintNanoseconds": 25_000_000,
                "constraintMachTicks": 25_000_000,
                "preemptible": False,
                "qualityOfService": "userInteractive",
                "threadPriority": 1.0,
            }
            for lane in range(2)
        ]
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
                "samplingLaneCount": 2,
                "schedulingPolicies": copy.deepcopy(scheduling_policies),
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

    def use_first_run_intervals(self, intervals):
        first_samples = sorted(
            (row for row in self.samples if row["run"] == "first"),
            key=lambda row: row["timestampNanoseconds"],
        )
        first_samples[0]["timestampNanoseconds"] = 1
        first_samples[0]["durationNanoseconds"] = 0
        for index, interval in enumerate(intervals, start=1):
            first_samples[index]["timestampNanoseconds"] = (
                first_samples[index - 1]["timestampNanoseconds"] + interval
            )
        first_samples[-1]["durationNanoseconds"] = 0
        end = first_samples[-1]["timestampNanoseconds"] + 1
        timestamps = [row["timestampNanoseconds"] for row in first_samples]
        gaps = [current - previous for previous, current in zip(timestamps, timestamps[1:])]
        all_gaps = [first_samples[0]["timestampNanoseconds"]] + gaps + [
            end - first_samples[-1]["timestampNanoseconds"]
        ]
        sorted_gaps = sorted(gaps)
        self.disk[0].update({
            "actualSampleCount": len(first_samples),
            "monitoringStartTime": 0,
            "monitoringEndTime": end,
            "maxObservedIntervalMilliseconds": max(all_gaps) / 1_000_000,
            "averageObservedIntervalMilliseconds": sum(gaps) / len(gaps) / 1_000_000,
            "p95ObservedIntervalMilliseconds": (
                sorted_gaps[math.ceil(0.95 * len(sorted_gaps)) - 1] / 1_000_000
            ),
            "samplingCoverage": (
                sum(min(gap, 100_000_000) for gap in all_gaps) / end
            ),
        })
        return first_samples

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

    def test_requires_successful_disk_sampler_scheduling_policy(self):
        del self.disk[0]["schedulingPolicies"]
        with self.assertRaisesRegex(ValueError, "missing scheduling policy"):
            self.validate()
        self.disk[0]["schedulingPolicies"] = copy.deepcopy(self.disk[1]["schedulingPolicies"])
        self.disk[0]["schedulingPolicies"][0]["timeConstraint"]["kernReturn"] = 46
        with self.assertRaisesRegex(ValueError, "application result"):
            self.validate()

    def test_rejects_gap_even_with_more_samples_than_expected(self):
        self.samples[6]["timestampNanoseconds"] += 501_000_000
        retimed = sorted(self.samples[:21], key=lambda row: row["timestampNanoseconds"])
        retimed[7:] = [{**row, "timestampNanoseconds": row["timestampNanoseconds"] + 600_000_000}
                       for row in retimed[7:]]
        self.disk[0]["monitoringEndTime"] += 600_000_000
        with self.assertRaisesRegex(ValueError, "INVALID disk sampling"):
            validate_disk_timing(self.disk[0], retimed, 2.6)

    def test_quarter_period_sampling_absorbs_wakeup_jitter_without_relaxing_gate(self):
        intervals = [20_000_000, 30_000_000] * 10
        samples = self.use_first_run_intervals(intervals)
        validate_disk_timing(self.disk[0], samples, sum(intervals) / 1_000_000_000)
        self.assertGreaterEqual(self.disk[0]["samplingCoverage"], 0.95)

    def test_rejects_peak_that_differs_from_samples(self):
        self.disk[0]["resources"]["persistentMain"]["peak"] = {"logicalBytes": 2, "physicalBytes": 2}
        with self.assertRaisesRegex(ValueError, "differs from raw evidence"):
            self.validate()


if __name__ == "__main__":
    unittest.main()
