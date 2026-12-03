#!/usr/bin/env python3
"""Unit checks for the timing and integrity of V3 disk evidence."""

import copy
import json
import math
import unittest

from check_v3_performance import (
    DISK_COMPONENTS,
    DISK_RESOURCES,
    InvalidMeasurement,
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
            samples = [{
                "run": name, "lane": None, "timestampNanoseconds": 1,
                "durationNanoseconds": 0, "volumeAvailableBytes": 1_000_000,
                "packPayloadBytes": 0, "bytes": copy.deepcopy(sizes),
            }]
            samples.extend({
                "run": name, "lane": index % 2,
                "timestampNanoseconds": 12_500_000 + index * 50_000_000,
                "durationNanoseconds": 50, "volumeAvailableBytes": 1_000_000,
                "packPayloadBytes": 0, "bytes": copy.deepcopy(sizes),
            } for index in range(40))
            samples.append({
                "run": name, "lane": None, "timestampNanoseconds": 2_000_000_000,
                "durationNanoseconds": 0, "volumeAvailableBytes": 1_000_000,
                "packPayloadBytes": 0, "bytes": copy.deepcopy(sizes),
            })
            self.samples.extend(samples)
            self.phases.append({"run": name, "peakPackPayloadBytes": 0})
            disk = {
                "run": name, "nominalIntervalMilliseconds": 100, "actualSampleCount": len(samples),
                "monitoringStartTime": 0, "monitoringEndTime": 2_000_000_001,
                "errno": None, "packPayloadBytes": 0, "packPayloadEndBytes": 0,
                "spoolPayloadBytes": 0,
                "samplingLaneCount": 2,
                "schedulingPolicies": copy.deepcopy(scheduling_policies),
                "volumeGrowthBytes": 0, "resources": {
                    resource: {"peak": size, "end": size, "current": size} for resource, size in sizes.items()
                },
            }
            self.update_timing_summary(disk, samples)
            self.disk.append(disk)

    def update_timing_summary(self, disk, samples):
        times = [row["timestampNanoseconds"] for row in samples]
        gaps = [current - previous for previous, current in zip(times, times[1:])]
        boundaries = [times[0] - disk["monitoringStartTime"],
                      disk["monitoringEndTime"] - times[-1]]
        all_gaps = boundaries[:1] + gaps + boundaries[1:]
        sorted_gaps = sorted(gaps)
        duration = disk["monitoringEndTime"] - disk["monitoringStartTime"]
        disk.update({
            "actualSampleCount": len(samples),
            "maxObservedIntervalMilliseconds": max(all_gaps) / 1_000_000,
            "averageObservedIntervalMilliseconds": sum(gaps) / len(gaps) / 1_000_000,
            "p95ObservedIntervalMilliseconds": (
                sorted_gaps[math.ceil(0.95 * len(sorted_gaps)) - 1] / 1_000_000
            ),
            "maxSampleDurationMilliseconds": max(
                row["durationNanoseconds"] for row in samples
            ) / 1_000_000,
            "samplingCoverage": sum(min(gap, 100_000_000) for gap in all_gaps) / duration,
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
        self.assertEqual(len(intervals), len(first_samples) - 1)
        first_samples[0]["timestampNanoseconds"] = 1
        for index, interval in enumerate(intervals, start=1):
            first_samples[index]["timestampNanoseconds"] = (
                first_samples[index - 1]["timestampNanoseconds"] + interval
            )
        end = first_samples[-1]["timestampNanoseconds"] + 1
        self.disk[0]["monitoringEndTime"] = end
        self.update_timing_summary(self.disk[0], first_samples)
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

    def test_requires_lane_provenance_for_every_sample(self):
        del self.samples[1]["lane"]
        with self.assertRaisesRegex(ValueError, "missing lane"):
            self.validate()

    def test_rejects_sample_lanes_that_do_not_match_policies(self):
        for row in self.samples[:42]:
            if row["lane"] is not None:
                row["lane"] = 0
        with self.assertRaisesRegex(InvalidMeasurement, "lanes do not match"):
            validate_disk_timing(self.disk[0], self.samples[:42], 2.0)

    def test_lane_duration_may_cross_another_lane_sample(self):
        first_samples = self.samples[:42]
        lane_zero = next(row for row in first_samples if row["lane"] == 0)
        lane_zero["durationNanoseconds"] = 60_000_000
        self.update_timing_summary(self.disk[0], first_samples)
        validate_disk_timing(self.disk[0], first_samples, 2.0)

    def test_overlap_cannot_hide_excess_same_lane_duration(self):
        first_samples = self.samples[:42]
        lane_zero = next(row for row in first_samples if row["lane"] == 0)
        lane_zero["durationNanoseconds"] = 100_000_001
        self.update_timing_summary(self.disk[0], first_samples)
        with self.assertRaisesRegex(InvalidMeasurement, "lane 0 timestamps or durations"):
            validate_disk_timing(self.disk[0], first_samples, 2.0)

    def test_rejects_gap_even_with_more_samples_than_expected(self):
        intervals = [20_000_000, 30_000_000] * 20 + [20_000_000]
        intervals[6] = 501_000_000
        retimed = self.use_first_run_intervals(intervals)
        with self.assertRaisesRegex(ValueError, "lane timestamps or durations|INVALID disk sampling"):
            validate_disk_timing(
                self.disk[0], retimed,
                (retimed[-1]["timestampNanoseconds"] + 1) / 1_000_000_000,
            )

    def test_quarter_period_sampling_absorbs_wakeup_jitter_without_relaxing_gate(self):
        intervals = [20_000_000, 30_000_000] * 20 + [20_000_000]
        samples = self.use_first_run_intervals(intervals)
        validate_disk_timing(
            self.disk[0], samples,
            (samples[-1]["timestampNanoseconds"] + 1) / 1_000_000_000,
        )
        self.assertGreaterEqual(self.disk[0]["samplingCoverage"], 0.95)

    def test_rejects_peak_that_differs_from_samples(self):
        self.disk[0]["resources"]["persistentMain"]["peak"] = {"logicalBytes": 2, "physicalBytes": 2}
        with self.assertRaisesRegex(ValueError, "differs from raw evidence"):
            self.validate()


if __name__ == "__main__":
    unittest.main()
