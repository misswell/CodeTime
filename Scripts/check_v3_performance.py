#!/usr/bin/env python3
"""Check Cloud Format v3 local-mirror backup and restore benchmarks."""

import argparse
import hashlib
import json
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


def disk_high_water(transcript: str, files: int) -> list[dict]:
    prefix = "V3PERF_DISK "
    rows = [json.loads(line[len(prefix):]) for line in transcript.splitlines() if line.startswith(prefix)]
    if len(rows) != 2 or any(not isinstance(row, dict) for row in rows):
        raise ValueError("expected one continuous disk recording for each backup")
    if {row.get("run") for row in rows} != {"first", "incremental"}:
        raise ValueError("disk recordings must cover first and incremental backup")
    limits = {
        "persistentTotalBytes": 250_000_000 if files == 100_000 else 1_000_000_000,
        "scratchTotalBytes": 300_000_000 if files == 100_000 else 2_000_000_000,
        "volumeGrowthBytes": 1_500_000_000 if files == 100_000 else 6_000_000_000,
        "spoolPhysicalBytes": 32 * 1024**2,
        "spoolPayloadBytes": 32 * 1024**2,
        "packPayloadBytes": 16 * 1024**2,
    }
    for row in rows:
        run = row["run"]
        if row.get("intervalMilliseconds") != 100 or type(row.get("sampleCount")) is not int or row["sampleCount"] < 10:
            raise ValueError(f"{run} disk recording has inadequate samples")
        for key, limit in limits.items():
            value = row.get(key)
            if type(value) is not int or not 0 <= value <= limit:
                raise ValueError(f"{run} {key} = {value!r}, expected 0 to {limit:,} bytes")
        for total, files_in_group in (
            ("persistentTotalBytes", ("persistentMainBytes", "persistentWALBytes", "persistentJournalBytes")),
            ("scratchTotalBytes", ("scanMainBytes", "scanWALBytes", "scanJournalBytes")),
        ):
            for key in files_in_group:
                value = row.get(key)
                minimum = 1 if key.endswith("MainBytes") else 0
                if type(value) is not int or not minimum <= value <= row[total]:
                    raise ValueError(f"{run} has invalid {key} in continuous disk recording")
    return rows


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
    result, restored = read_metrics(text, args.files, args.require_restore)
    disk = disk_high_water(text, args.files) if args.require_disk_high_water else []
    phases = resource_samples(text, result, restored) if args.report or args.require_resource_samples else []
    if args.report:
        report = {
            **ci_identity(), "configuration": "release", "gate": "PASS", "backup": result,
            "restore": restored, "resource_phases": phases, "disk_high_water": disk,
            "transcript_sha256": hashlib.sha256(transcript).hexdigest(),
            "benchmark_binary_sha256": hashlib.sha256(args.binary.read_bytes()).hexdigest(),
        }
        args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"v3 performance gate ({args.files:,} files): PASS")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"v3 performance gate: FAIL ({error})")
