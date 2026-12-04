#!/usr/bin/env python3
"""Validate single-Mac iCloud acceptance evidence.

Usage:
    check_single_mac_evidence.py <evidence-dir> <candidate-sha256> <commit>

This is the release gate for the revised scope: one Mac + iCloud Drive. It does
not require a second Mac and never treats unverified multi-device features as a
release capability.
"""
import glob
import hashlib
import json
import os
from pathlib import Path
import re
import sys

REQUIRED = {
    "backup_created": {"commit_published": True},
    "upload_confirmed": {"upload_confirmed": True, "pending_tasks": 0},
    "app_restart": {"snapshot_readable_after_restart": True},
    "cache_cleared": {"cache_bytes": 0},
    "redownload_from_icloud": {"redownloaded": True},
    "restore_to_new_directory": {},
    "sha256_all_files": {"sha256_all": True},
    "metadata_and_symlinks": {"modes": True, "mtimes": True, "symlinks": True},
    "upload_interruption": {
        "snapshot_not_published": True,
        "spool_preserved": True,
        "retry_completed": True,
    },
    "upload_crash_recovery": {"journal_recovered": True, "no_duplicate_upload": True},
    "restore_interruption": {"partial_rejected": True, "resume_completed": True},
    "gc_safe_single_device": {
        "active_restore_blocks_delete": True,
        "referenced_objects_protected": True,
        "pack_protected": True,
        "incomplete_reference_aborts": True,
        "resume_idempotent": True,
    },
    "space_management": {
        "spool_within_budget": True,
        "cache_within_budget": True,
        "locks_bounded": True,
    },
}


def fail(message: str) -> None:
    print(f"single-mac evidence: FAIL ({message})", file=sys.stderr)
    sys.exit(1)


PREFIX = "CODETIME_SINGLE_MAC_EVIDENCE "
IDENTITY = ("host", "device_id", "app_version", "app_build", "run_id", "candidate_sha256", "commit")


def runtime_events(data: bytes, candidate: str, commit: str) -> dict:
    events = {}
    identity = None
    for line in data.decode("utf-8").splitlines():
        if not line.startswith(PREFIX):
            continue
        event = json.loads(line[len(PREFIX):])
        scenario = event.get("scenario")
        if scenario not in REQUIRED or scenario in events:
            fail(f"invalid or duplicate runtime scenario: {scenario!r}")
        fields = tuple(event.get(key) for key in IDENTITY)
        if not all(isinstance(value, str) and value for value in fields):
            fail(f"{scenario} runtime identity is incomplete")
        if identity is not None and identity != fields:
            fail("runtime records must come from one host, build and run")
        identity = fields
        if (event["candidate_sha256"] != candidate or event["commit"] != commit
                or event.get("producer") != "codetime-signed-app-icloud-v1"
                or event.get("evidence_kind") != "real"):
            fail(f"{scenario} runtime candidate/source mismatch")
        events[scenario] = event
    if not events:
        fail("runtime log does not contain CodeTime scenario results")
    return events


def validate_measurements(scenario: str, event: dict) -> None:
    measurements = event.get("measurements")
    if not isinstance(measurements, dict) or not measurements:
        fail(f"{scenario} lacks runtime measurements")
    def valid_hash(value: object) -> bool:
        return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None
    if scenario in ("backup_created", "upload_confirmed"):
        if (not measurements.get("snapshot_id") or measurements.get("provider_uploaded") is not True
                or not valid_hash(measurements.get("manifest_sha256"))):
            fail(f"{scenario} lacks a confirmed provider commit")
    elif scenario == "redownload_from_icloud":
        if (measurements.get("before_eviction") != "current" or measurements.get("before") != "notDownloaded"
                or measurements.get("after") != "current" or not valid_hash(measurements.get("pack_id"))):
            fail("real iCloud eviction and download were not observed")
    elif scenario == "sha256_all_files":
        source = measurements.get("source_sha256")
        restored = measurements.get("restored_sha256")
        checked = event.get("assertions", {}).get("checked_files")
        expected = event.get("assertions", {}).get("expected_files")
        if (type(checked) is not int or checked <= 0 or checked != expected
                or not isinstance(source, dict) or len(source) != checked or source != restored
                or not all(valid_hash(value) for value in source.values())):
            fail("runtime source and restored SHA-256 maps differ")

    elif scenario == "app_restart":
        before = measurements.get("backup_pid")
        after = measurements.get("restarted_pid")
        if (type(before) is not int or type(after) is not int or before <= 0 or after <= 0
                or before == after or not valid_hash(measurements.get("root_node"))):
            fail("independent restart and readable root were not observed")
    elif scenario == "cache_cleared":
        if not positive_counts(measurements, "before_bytes"):
            fail("download cache was empty before clear")
    elif scenario == "upload_interruption":
        if not positive_counts(measurements, "preserved_bytes", "pending_before_retry", "retried_uploads"):
            fail("upload interruption did not preserve and retry staged work")
    elif scenario == "upload_crash_recovery":
        if (measurements.get("previous_uploading"), measurements.get("already_present"),
                measurements.get("new_uploads")) != (1, 1, 0):
            fail("crash recovery did not reconcile the confirmed upload")
    elif scenario == "restore_interruption":
        if not positive_counts(measurements, "staged_files_reused"):
            fail("restoration did not reuse verified staging")
    elif scenario == "restore_to_new_directory":
        if not positive_counts(measurements, "restored_bytes"):
            fail("restore did not write data")
    elif scenario == "metadata_and_symlinks":
        if (not positive_counts(measurements, "mode") or not measurements.get("mtime") or not measurements.get("link_target")
                or measurements.get("empty_directory") is not True or measurements.get("hidden_file") is not True):
            fail("restored metadata measurements are incomplete")
    elif scenario == "gc_safe_single_device":
        if (not measurements.get("epoch") or not valid_hash(measurements.get("retained_pack"))
                or not valid_hash(measurements.get("retained_object"))):
            fail("GC epoch or retained references missing")
    elif scenario == "space_management":
        for name, unit in (("cache", "bytes"), ("spool", "bytes"), ("lock", "files")):
            used = measurements.get(f"{name}_{unit}")
            limit = measurements.get(f"{name}_limit")
            if type(limit) is not int or type(used) is not int or limit <= 0 or not 0 <= used <= limit:
                fail(f"{name} space measurement is outside its budget")


def positive_counts(measurements: dict, *keys: str) -> bool:
    return all(type(measurements.get(key)) is int and measurements[key] > 0 for key in keys)


def evidence_digest(directory: str) -> str:
    path = Path(directory)
    files = list(path.glob("*.json"))
    if (path / "runtime.log").is_file():
        files.append(path / "runtime.log")
    digest = hashlib.sha256()
    for file in sorted(files):
        digest.update(file.name.encode("utf-8") + b"\0")
        digest.update(hashlib.sha256(file.read_bytes()).digest())
    return digest.hexdigest()


def collect(transcript: str, directory: str, candidate: str, commit: str) -> None:
    data = Path(transcript).read_bytes()
    events = runtime_events(data, candidate, commit)
    path = Path(directory)
    path.mkdir()
    (path / "runtime.log").write_bytes(data)
    digest = hashlib.sha256(data).hexdigest()
    for scenario, event in events.items():
        entry = {**event, "runtime_log_sha256": digest}
        (path / f"{scenario}.json").write_text(json.dumps(entry, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    validate(directory, candidate, commit, allow_fixture=False)


def validate(directory: str, candidate: str, commit: str, allow_fixture: bool) -> None:
    if not os.path.isdir(directory):
        fail(f"missing evidence directory: {directory}")
    if not re.fullmatch(r"[a-f0-9]{64}", candidate) or not re.fullmatch(r"[a-f0-9]{40}", commit):
        fail("expected candidate SHA-256 and Git commit are required")
    seen = {}
    hosts = set()
    devices = set()
    for path in sorted(glob.glob(os.path.join(directory, "*.json"))):
        try:
            entry = json.load(open(path, encoding="utf-8"))
        except Exception as error:
            fail(f"{path}: invalid JSON: {error}")
        scenario = entry.get("scenario")
        if scenario not in REQUIRED:
            fail(f"{path}: unknown scenario {scenario!r}")
        if scenario in seen:
            fail(f"duplicate scenario evidence: {scenario}")
        if entry.get("result") != "passed":
            fail(f"{scenario} result is {entry.get('result')!r}")
        evidence_kind = entry.get("evidence_kind")
        if evidence_kind not in ("real", "fixture"):
            fail(f"{scenario} lacks evidence_kind (real|fixture)")
        if evidence_kind != "real" and not allow_fixture:
            fail(f"{scenario} is fixture evidence and cannot pass the release gate")
        if entry.get("candidate_sha256") != candidate:
            fail(f"{scenario} candidate hash mismatch")
        if entry.get("commit") != commit:
            fail(f"{scenario} commit mismatch")
        host = entry.get("host")
        device = entry.get("device_id")
        if not host or not device or not entry.get("app_version"):
            fail(f"{scenario} lacks host/device/app version")
        hosts.add(host)
        devices.add(device)
        assertions = entry.get("assertions")
        if not isinstance(assertions, dict):
            fail(f"{scenario} assertions missing")
        for key, expected in REQUIRED[scenario].items():
            if type(assertions.get(key)) is not type(expected) or assertions[key] != expected:
                fail(f"{scenario} assertion {key} must be {expected!r}, got {assertions.get(key)!r}")
        if scenario == "restore_to_new_directory":
            if type(assertions.get("expected_files")) is not int or assertions["expected_files"] <= 0 or assertions.get("restored_files") != assertions["expected_files"]:
                fail("restored_files != expected_files")
        if scenario == "sha256_all_files":
            if type(assertions.get("expected_files")) is not int or assertions["expected_files"] <= 0 or assertions.get("checked_files") != assertions["expected_files"]:
                fail("sha256_all_files did not check every file")
        seen[scenario] = entry
    missing = sorted(set(REQUIRED) - set(seen))
    if missing:
        fail("missing scenarios: " + ", ".join(missing))
    if len(hosts) != 1 or len(devices) != 1:
        fail("single-Mac evidence must come from exactly one host/device")
    kinds = {entry["evidence_kind"] for entry in seen.values()}
    if len(kinds) != 1:
        fail("evidence cannot mix runtime records and fixtures")
    if kinds == {"real"}:
        path = Path(directory) / "runtime.log"
        if not path.is_file():
            fail("missing CodeTime runtime log")
        log_data = path.read_bytes()
        digest = hashlib.sha256(log_data).hexdigest()
        events = runtime_events(log_data, candidate, commit)
        for scenario, entry in seen.items():
            if entry.get("runtime_log_sha256") != digest:
                fail(f"{scenario} runtime log SHA-256 mismatch")
            event = events.get(scenario)
            if event != {k: v for k, v in entry.items() if k != "runtime_log_sha256"}:
                fail(f"{scenario} differs from the CodeTime runtime log")
            validate_measurements(scenario, event)
    print(f"single-mac evidence: PASS ({len(seen)} scenarios, host={next(iter(hosts))})")


def main() -> None:
    try:
        if len(sys.argv) == 6 and sys.argv[1] == "--collect":
            collect(*sys.argv[2:])
        elif len(sys.argv) == 3 and sys.argv[1] == "--hash":
            print(evidence_digest(sys.argv[2]))
        elif len(sys.argv) == 4:
            validate(*sys.argv[1:], allow_fixture=os.environ.get("SINGLE_MAC_ACCEPTANCE_ALLOW_FIXTURE") == "1")
        else:
            fail("usage: check_single_mac_evidence.py <dir> <candidate-sha256> <commit>")
    except (OSError, ValueError, TypeError, AttributeError) as error:
        fail(f"unreadable runtime evidence: {error}")


if __name__ == "__main__":
    main()
