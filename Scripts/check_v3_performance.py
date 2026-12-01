#!/usr/bin/env python3
"""Check the Cloud Format v3 million-file local mirror benchmark."""

import json
import sys
from pathlib import Path


def main(log: Path) -> None:
    prefix = "V3PERF_RESULT "
    rows = [line[len(prefix):] for line in log.read_text().splitlines() if line.startswith(prefix)]
    if len(rows) != 1:
        raise ValueError(f"expected one benchmark result, found {len(rows)}")
    result = json.loads(rows[0])
    if not isinstance(result, dict):
        raise ValueError("benchmark result must be a JSON object")
    expected = {
        "scenario": "many-small-files",
        "files": 1_000_000,
        "logicalBytes": 1_024_000_000,
        "committed": True,
        "secondFilesReused": 1_000_000,
        "secondBytesUploaded": 0,
    }
    for key, value in expected.items():
        actual = result.get(key)
        if type(actual) is not type(value) or actual != value:
            raise ValueError(f"{key} = {actual!r}, expected {value!r}")

    # Keep headroom over the archived million-file baseline for runner variance.
    limits = {"peakMemoryBytes": 2_800_000_000, "databaseBytes": 3_350_000_000}
    for key, limit in limits.items():
        value = result.get(key)
        if type(value) is not int or not 0 < value <= limit:
            raise ValueError(f"{key} = {value!r}, expected 1 to {limit:,} bytes")

    print("v3 million-file performance gate: PASS")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: check_v3_performance.py <benchmark-log>")
    try:
        main(Path(sys.argv[1]))
    except (OSError, ValueError) as error:
        sys.exit(f"v3 million-file performance gate: FAIL ({error})")
