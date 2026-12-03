#!/usr/bin/env python3
"""Check Cloud Format v3 local-mirror backup and restore benchmarks."""

import argparse
import hashlib
import json
import math
import os
import subprocess
import sys
from pathlib import Path


def result_with_prefix(transcript: str, name: str) -> dict:
    prefix = name + " "
    rows = [line[len(prefix):] for line in transcript.splitlines() if line.startswith(prefix)]
    if len(rows) != 1:
        raise ValueError(f"expected one {name} result, found {len(rows)}")
    result = json.loads(rows[0])
    if not isinstance(result, dict):
        raise ValueError("benchmark result must be a JSON object")
    return result


def read_metrics(transcript: str, files: int, require_restore: bool) -> tuple[dict, dict | None]:
    result = result_with_prefix(transcript, "V3PERF_RESULT")
    expected = {
        "scenario": "many-small-files",
        "files": files,
        "logicalBytes": files * 1024,
        "committed": True,
        "secondFilesReused": files,
        "secondBytesUploaded": 0,
        "spoolBytesAfter": 0,
    }
    for key, value in expected.items():
        actual = result.get(key)
        if type(actual) is not type(value) or actual != value:
            raise ValueError(f"{key} = {actual!r}, expected {value!r}")

    rss, database = (350_000_000, 250_000_000) if files == 100_000 else (600_000_000, 1_000_000_000)
    limits = {"peakMemoryBytes": rss, "databaseBytes": database}
    for key, limit in limits.items():
        value = result.get(key)
        if type(value) is not int or not 0 < value <= limit:
            raise ValueError(f"{key} = {value!r}, expected 1 to {limit:,} bytes")

    restored = result_with_prefix(transcript, "V3RESTOREPERF_RESULT") if require_restore else None
    if restored is not None and (restored.get("files") != files or restored.get("metadataFailures") != 0):
        raise ValueError("restore did not verify all files and metadata")
    return result, restored


def ci_identity() -> dict:
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    run = os.getenv("GITHUB_RUN_ID", "")
    attempt = os.getenv("GITHUB_RUN_ATTEMPT", "")
    if (os.getenv("GITHUB_ACTIONS") != "true" or os.getenv("GITHUB_SHA") != commit
            or not run.isdigit() or not attempt.isdigit()):
        raise ValueError("performance evidence must come from the current GitHub workflow checkout")
    return {"commit": commit, "run_id": run, "run_attempt": attempt}


def check_large_file(transcript: str, require_restore: bool) -> None:
    result = result_with_prefix(transcript, "V3PERF_RESULT")
    bytes_expected = 10 * 1024**3
    scenario = str(result.get("scenario", ""))
    if (not scenario.startswith("single-large-file") or result.get("logicalBytes") != bytes_expected
            or result.get("files") != 1 or result.get("committed") is not True
            or result.get("spoolBytesAfter") != 0):
        raise ValueError("10 GiB benchmark did not commit the expected file")
    if require_restore:
        restored = result_with_prefix(transcript, "V3RESTOREPERF_RESULT")
        if (restored.get("files") != 1 or restored.get("bytes") != bytes_expected
                or restored.get("metadataFailures") != 0):
            raise ValueError("10 GiB restore did not verify the complete file and metadata")


def resource_samples(transcript: str, backup: dict, restore: dict | None) -> list[dict]:
    fields = (
        "residentBytes", "processPeakRSSBytes", "temporaryIndexPhysicalBytes", "peakPackPayloadBytes",
        "spoolPhysicalBytes", "indexDirectoryPhysicalBytes", "cachePhysicalBytes",
        "localMirrorPhysicalBytes", "volumeAvailableBytes",
    )
    required = {"scan", "reusePreflight", "upload", "merkle", "verifyReferences", "commitMarker", "localIndex"}
    prefix = "V3PERF_PHASE "
    rows = [json.loads(line[len(prefix):]) for line in transcript.splitlines() if line.startswith(prefix)]
    if not all(isinstance(row, dict) and all(type(row.get(key)) is int and row[key] >= 0 for key in fields)
               for row in rows):
        raise ValueError("candidate has invalid RSS or disk samples")
    for run in ("first", "incremental"):
        if {row.get("phase") for row in rows if row.get("run") == run} != required:
            raise ValueError(f"{run} backup is missing resource phases")
    if restore is None:
        raise ValueError("candidate resource reporting requires a verified restore")
    for label, record, keys in (
        ("backup", backup, ("sampledVolumeGrowthBytes", "peakSpoolPayloadBytes", "sqliteDatabaseBytes", "sqliteWALBytes")),
        ("restore", restore, ("sampledVolumeGrowthBytes",)),
    ):
        for key in keys:
            if type(record.get(key)) is not int or record[key] < 0:
                raise ValueError(f"{label} missing a valid {key}")
    return rows


SQLITE_PARTS = ("Main", "WAL", "SHM", "Journal")
DISK_GROUPS = {
    "persistentTotal": tuple("persistent" + part for part in SQLITE_PARTS),
    "scratchTotal": tuple(prefix + part for prefix in ("scan", "registry") for part in SQLITE_PARTS),
}
DISK_RESOURCES = {*DISK_GROUPS, *(key for keys in DISK_GROUPS.values() for key in keys),
                  "spool", "pack", "cache", "recovery", "otherTemporary"}
DISK_COMPONENTS = ("logicalBytes", "physicalBytes")
NANOSECONDS_PER_MS = 1_000_000
NOMINAL_NS = 100 * NANOSECONDS_PER_MS
MAX_GAP_NS = 500 * NANOSECONDS_PER_MS


class InvalidMeasurement(ValueError):
    """A timing record cannot support a performance conclusion."""


def disk_rows(transcript: str, marker: str) -> dict[str, list[dict]]:
    prefix = marker + " "
    grouped = {"first": [], "incremental": []}
    for line in transcript.splitlines():
        if not line.startswith(prefix):
            continue
        row = json.loads(line[len(prefix):])
        if not isinstance(row, dict) or row.get("run") not in grouped:
            raise ValueError(f"{marker} has an unexpected backup label")
        grouped[row["run"]].append(row)
    return grouped


def nonnegative_integer(row: dict, key: str) -> int:
    value = row.get(key)
    if type(value) is not int or value < 0:
        raise ValueError(f"invalid disk evidence {key} = {value!r}")
    return value


def validate_scheduling_policy(record: dict) -> set[int]:
    if nonnegative_integer(record, "samplingLaneCount") != 2:
        raise ValueError("disk evidence must contain two independent sampling lanes")
    policies = record.get("schedulingPolicies")
    if not isinstance(policies, list) or len(policies) != 2:
        raise ValueError("disk evidence is missing scheduling policy data")

    def policy_call(name: str, value: object) -> dict:
        if not isinstance(value, dict) or value.get("policy") != name:
            raise ValueError(f"invalid {name} evidence")
        if type(value.get("applied")) is not bool or type(value.get("kernReturn")) is not int:
            raise ValueError(f"invalid {name} application result")
        if value["applied"] != (value["kernReturn"] == 0):
            raise ValueError(f"inconsistent {name} application result")
        return value

    policy_lanes = set()
    for expected_lane, policy in enumerate(policies):
        if not isinstance(policy, dict) or policy.get("lane") != expected_lane:
            raise ValueError("disk evidence scheduling lanes are not ordered and complete")
        expected_offset = 25_000_000 if expected_lane == 0 else 12_500_000
        if nonnegative_integer(policy, "deadlineOffsetNanoseconds") != expected_offset:
            raise ValueError("disk evidence scheduling lane offset is invalid")

        primary = policy_call("THREAD_TIME_CONSTRAINT_POLICY", policy.get("timeConstraint"))
        fallback = policy.get("precedenceFallback")
        if fallback is not None:
            fallback = policy_call("THREAD_PRECEDENCE_POLICY", fallback)
            if type(fallback.get("importance")) is not int:
                raise ValueError("invalid precedence fallback importance")

        selected = policy.get("selectedPolicy")
        if primary["applied"]:
            if selected != primary["policy"]:
                raise ValueError("scheduling policy selection does not match successful primary policy")
            if fallback is not None:
                raise ValueError("unexpected precedence fallback after successful primary policy")
        elif fallback is not None and fallback["applied"]:
            if selected != fallback["policy"]:
                raise ValueError("scheduling policy selection does not match successful fallback")
        else:
            raise ValueError("no scheduling policy could be applied")

        if nonnegative_integer(policy, "timebaseResult") != 0:
            raise ValueError("mach timebase conversion failed")
        numerator = nonnegative_integer(policy, "timebaseNumerator")
        denominator = nonnegative_integer(policy, "timebaseDenominator")
        if numerator == 0 or denominator == 0:
            raise ValueError("invalid mach timebase")
        conversions = {
            "period": ("Nanoseconds", "MachTicks", 25_000_000),
            "computation": ("Nanoseconds", "MachTicks", 20_000_000),
            "constraint": ("Nanoseconds", "MachTicks", 25_000_000),
        }
        converted = {}
        for label, (nanoseconds_key, ticks_key, expected_ns) in conversions.items():
            nanoseconds = nonnegative_integer(policy, label + nanoseconds_key)
            ticks = nonnegative_integer(policy, label + ticks_key)
            if nanoseconds != expected_ns:
                raise ValueError(f"unexpected disk sampler policy {label}")
            expected_ticks = (nanoseconds * denominator + numerator - 1) // numerator
            if ticks != expected_ticks or ticks > 2**32 - 1:
                raise ValueError(f"invalid disk sampler policy {label} mach ticks")
            converted[label] = ticks
        if not converted["computation"] <= converted["constraint"] <= converted["period"]:
            raise ValueError("disk sampler policy violates computation <= constraint <= period")
        if policy.get("preemptible") is not False:
            raise ValueError("disk sampler policy must be nonpreemptible")
        if policy.get("qualityOfService") != "userInteractive":
            raise ValueError("disk sampler policy lost userInteractive QoS")
        priority = policy.get("threadPriority")
        if type(priority) not in (int, float) or not math.isclose(priority, 1.0, abs_tol=1e-9):
            raise ValueError("disk sampler policy lost maximum thread priority")
        policy_lanes.add(expected_lane)
    return policy_lanes


def validate_sample(row: dict) -> None:
    if "lane" not in row:
        raise ValueError("disk sample is missing lane provenance")
    lane = row["lane"]
    if lane is not None and (type(lane) is not int or lane < 0):
        raise ValueError("disk sample has invalid lane provenance")
    for key in ("timestampNanoseconds", "durationNanoseconds", "volumeAvailableBytes", "packPayloadBytes"):
        nonnegative_integer(row, key)
    sizes = row.get("bytes")
    if not isinstance(sizes, dict) or set(sizes) != DISK_RESOURCES:
        raise ValueError("disk sample is missing required resource measurements")
    for resource, size in sizes.items():
        if not isinstance(size, dict) or set(size) != set(DISK_COMPONENTS):
            raise ValueError(f"invalid disk sample for {resource}")
        for key in DISK_COMPONENTS:
            nonnegative_integer(size, key)
    for total, parts in DISK_GROUPS.items():
        for key in DISK_COMPONENTS:
            if sizes[total][key] != sum(sizes[part][key] for part in parts):
                raise ValueError(f"disk sample total does not match {total} {key}")


def validate_disk_timing(record: dict, samples: list[dict], elapsed_seconds: float) -> None:
    if (record.get("errno") is not None or "errno" not in record
            or len(samples) != nonnegative_integer(record, "actualSampleCount") or len(samples) < 10
            or nonnegative_integer(record, "nominalIntervalMilliseconds") != 100):
        raise InvalidMeasurement("disk sampler failed or actual sample count is invalid")
    policy_lanes = validate_scheduling_policy(record)
    start = nonnegative_integer(record, "monitoringStartTime")
    end = nonnegative_integer(record, "monitoringEndTime")
    times = [sample["timestampNanoseconds"] for sample in samples]
    durations = [sample["durationNanoseconds"] for sample in samples]
    gaps = [current - previous for previous, current in zip(times, times[1:])]
    boundaries = [times[0] - start, end - times[-1]]
    if (end <= start or min(boundaries) < 0 or any(gap <= 0 for gap in gaps)
            or any(duration > end - timestamp for timestamp, duration in zip(times, durations))):
        raise InvalidMeasurement("disk sample timestamps or durations are inconsistent")

    sample_lanes = {sample["lane"] for sample in samples if sample["lane"] is not None}
    if sample_lanes != policy_lanes:
        raise InvalidMeasurement("disk sample lanes do not match scheduling policies")
    for lane in sorted(policy_lanes):
        lane_samples = sorted(
            (sample for sample in samples if sample["lane"] == lane),
            key=lambda sample: sample["timestampNanoseconds"],
        )
        if len(lane_samples) < 2:
            raise InvalidMeasurement(f"disk sample lane {lane} has too few samples")
        for current, following in zip(lane_samples, lane_samples[1:]):
            lane_gap = following["timestampNanoseconds"] - current["timestampNanoseconds"]
            if lane_gap <= 0 or current["durationNanoseconds"] > lane_gap:
                raise InvalidMeasurement(f"disk sample lane {lane} timestamps or durations are inconsistent")
        if lane_samples[-1]["durationNanoseconds"] > end - lane_samples[-1]["timestampNanoseconds"]:
            raise InvalidMeasurement(f"disk sample lane {lane} extends beyond the monitoring interval")
    duration = end - start
    max_interval = max(gaps + boundaries)
    coverage = sum(min(gap, NOMINAL_NS) for gap in gaps + boundaries) / duration
    if max_interval > MAX_GAP_NS or coverage < 0.95 or len(samples) < 0.95 * duration / NOMINAL_NS:
        raise InvalidMeasurement(
            f"INVALID disk sampling window: maximum {max_interval / NANOSECONDS_PER_MS:.2f} ms, coverage {coverage:.4f}"
        )
    if abs(duration / 1e9 - elapsed_seconds) > 0.5:
        raise InvalidMeasurement("disk sampler did not cover the logged backup duration")
    sorted_gaps = sorted(gaps)
    p95 = sorted_gaps[math.ceil(0.95 * len(sorted_gaps)) - 1]
    expected = {
        "maxObservedIntervalMilliseconds": max_interval / NANOSECONDS_PER_MS,
        "averageObservedIntervalMilliseconds": sum(gaps) / len(gaps) / NANOSECONDS_PER_MS,
        "p95ObservedIntervalMilliseconds": p95 / NANOSECONDS_PER_MS,
        "maxSampleDurationMilliseconds": max(durations) / NANOSECONDS_PER_MS,
        "samplingCoverage": coverage,
    }
    for key, value in expected.items():
        actual = record.get(key)
        if type(actual) not in (int, float) or not math.isclose(actual, value, rel_tol=1e-9, abs_tol=1e-9):
            raise InvalidMeasurement(f"disk timing summary differs from raw samples for {key}")


def disk_high_water(transcript: str, files: int, backup: dict, phases: list[dict]) -> list[dict]:
    summaries = disk_rows(transcript, "V3PERF_DISK")
    recordings = disk_rows(transcript, "V3PERF_DISK_SAMPLE")
    reports = []
    for run, elapsed_key in (("first", "backupSeconds"), ("incremental", "secondSeconds")):
        if len(summaries[run]) != 1:
            raise ValueError(f"expected one disk measurement summary for {run}")
        row = summaries[run][0]
        samples = recordings[run]
        for sample in samples:
            validate_sample(sample)
        elapsed = backup.get(elapsed_key)
        if type(elapsed) not in (int, float) or not math.isfinite(elapsed) or elapsed <= 0:
            raise ValueError(f"invalid elapsed time for {run}")
        validate_disk_timing(row, samples, elapsed)

        sizes = row.get("resources")
        if not isinstance(sizes, dict) or set(sizes) != DISK_RESOURCES:
            raise ValueError(f"{run} disk summary is missing resource measurements")
        for resource in DISK_RESOURCES:
            final = samples[-1]["bytes"][resource]
            expected_peak = {
                key: max(sample["bytes"][resource][key] for sample in samples) for key in DISK_COMPONENTS
            }
            if sizes[resource] != {"current": final, "end": final, "peak": expected_peak}:
                raise ValueError(f"{run} {resource} disk summary differs from raw evidence")

        growth = max(0, samples[0]["volumeAvailableBytes"] - min(sample["volumeAvailableBytes"] for sample in samples))
        if nonnegative_integer(row, "volumeGrowthBytes") != growth:
            raise ValueError(f"{run} volume growth differs from raw evidence")
        limits = {
            "persistentTotal": 250_000_000 if files == 100_000 else 1_000_000_000,
            "scratchTotal": 300_000_000 if files == 100_000 else 2_000_000_000,
            "spool": 32 * 1024**2,
        }
        for resource, limit in limits.items():
            peak = sizes[resource]["peak"]["physicalBytes"]
            if peak > limit:
                raise ValueError(f"{run} {resource} physical peak {peak:,} exceeds {limit:,} bytes")
        if sizes["persistentMain"]["peak"]["physicalBytes"] == 0 or sizes["scanMain"]["peak"]["physicalBytes"] == 0:
            raise ValueError(f"{run} database measurements are empty")
        volume_limit = 1_500_000_000 if files == 100_000 else 6_000_000_000
        if growth > volume_limit:
            raise ValueError(f"{run} volume growth {growth:,} exceeds {volume_limit:,} bytes")
        spool = nonnegative_integer(row, "spoolPayloadBytes")
        pack = nonnegative_integer(row, "packPayloadBytes")
        if spool > 32 * 1024**2 or pack > 16 * 1024**2:
            raise ValueError(f"{run} spool or pack payload exceeds the performance gate")
        if pack != max(phase["peakPackPayloadBytes"] for phase in phases if phase["run"] == run):
            raise ValueError(f"{run} pack payload differs from phase evidence")
        pack_end = nonnegative_integer(row, "packPayloadEndBytes")
        if pack_end != 0 or pack_end != samples[-1]["packPayloadBytes"] or pack < max(s["packPayloadBytes"] for s in samples):
            raise ValueError(f"{run} pack payload peak or end differs from raw evidence")
        reports.append(row)
    if max(report["spoolPayloadBytes"] for report in reports) != backup.get("peakSpoolPayloadBytes"):
        raise ValueError("spool high water differs from backup result")
    return reports


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    workload = parser.add_mutually_exclusive_group()
    workload.add_argument("--files", type=int, choices=(100_000, 1_000_000), default=1_000_000)
    workload.add_argument("--large", action="store_true", help="check the weekly 10 GiB workload")
    parser.add_argument("--require-restore", action="store_true")
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--require-resource-samples", action="store_true")
    parser.add_argument("--require-disk-high-water", action="store_true")
    args = parser.parse_args()
    if args.report and (not args.binary or not args.require_restore):
        parser.error("--report requires --binary and --require-restore")

    transcript = args.log.read_bytes()
    text = transcript.decode("utf-8")
    if args.large:
        if args.report:
            parser.error("--report is for candidate file-count benchmarks")
        check_large_file(text, args.require_restore)
        print("v3 performance gate (10 GiB file): PASS")
        return
    report = None
    if args.report:
        report = {
            **ci_identity(), "configuration": "release",
            "transcript_sha256": hashlib.sha256(transcript).hexdigest(),
            "benchmark_binary_sha256": hashlib.sha256(args.binary.read_bytes()).hexdigest(),
        }
    try:
        result, restored = read_metrics(text, args.files, args.require_restore)
        phases = (resource_samples(text, result, restored)
                  if args.report or args.require_resource_samples or args.require_disk_high_water else [])
        disk = disk_high_water(text, args.files, result, phases) if args.require_disk_high_water else []
        if report is not None:
            report.update(gate="PASS", backup=result, restore=restored, resource_phases=phases, disk_high_water=disk)
    except ValueError as error:
        if report is not None:
            report.update(gate="INVALID" if isinstance(error, InvalidMeasurement) else "FAIL", error=str(error))
        raise
    finally:
        if report is not None:
            args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"v3 performance gate ({args.files:,} files): PASS")


if __name__ == "__main__":
    try:
        main()
    except InvalidMeasurement as error:
        sys.exit(f"v3 performance gate: INVALID ({error})")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"v3 performance gate: FAIL ({error})")
