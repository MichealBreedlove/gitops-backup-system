"""Recover a synthetic INI file from two snapshots using only local scratch space."""

import configparser
import hashlib
import json
import platform
import runpy
from datetime import datetime, timezone
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from time import perf_counter_ns


HERE = Path(__file__).resolve().parent
# The isolated Python launch excludes the script directory from sys.path.
DRILL = runpy.run_path(str(HERE / "restore_drill.py"))
RUNS = 5


def checksum(content):
    return hashlib.sha256(content).digest()


def recover(candidates, target):
    """Try a bounded, newest-first list. Surface local storage errors to the caller."""
    rejected = []
    for path, expected in candidates:
        with TemporaryDirectory(dir=target.parent, prefix="stage-") as tmp:
            staged = Path(tmp) / "collector.ini"
            try:
                DRILL["restore"](path, staged, expected)
            except FileNotFoundError as exc:
                if exc.filename != str(path):
                    raise
                rejected.append("missing")
            except DRILL["IntegrityError"]:
                rejected.append("checksum")
            except configparser.Error:
                rejected.append("syntax")
            except (ValueError, KeyError):
                rejected.append("settings")
            else:
                # The original target stays intact until validation succeeds.
                staged.replace(target)
                DRILL["verify"](target, expected)
                return path.stem, rejected
    return "preserved", rejected


def trial(source, items, expected):
    with TemporaryDirectory(dir=HERE, prefix="recovery-") as tmp:
        root = Path(tmp)
        active = root / "active"
        active.mkdir()
        target = active / "collector.ini"
        previous = b"# existing configuration\n" + source
        target.write_bytes(previous)
        candidates = []
        for name, (contents, digest) in zip(("newest", "older"), items, strict=True):
            path = root / (name + ".ini")
            if contents is not None:
                path.write_bytes(contents)
            candidates.append((path, digest))

        start = perf_counter_ns()
        outcome = recover(candidates, target)
        elapsed = perf_counter_ns() - start

        if outcome != expected:
            raise AssertionError(f"Expected {expected}, got {outcome}")
        wanted = previous if outcome[0] == "preserved" else source
        if target.read_bytes() != wanted or set(active.iterdir()) != {target}:
            raise AssertionError("Unexpected destination bytes or abandoned staging files")
        return elapsed


def main():
    source = DRILL["FIXTURE"].read_bytes().replace(b"\r\n", b"\n")
    altered = source.replace(b"retention_days = 14", b"retention_days = 15")
    malformed = b"broken header\n" + source
    valid = (source, checksum(source))
    corrupt = (altered, checksum(source))
    policy = (altered, checksum(altered))
    syntax = (malformed, checksum(malformed))
    missing = (None, checksum(source))
    cases = [
        ("healthy", (valid, missing), ("newest", [])),
        ("missing", (missing, valid), ("older", ["missing"])),
        ("changed_bytes", (corrupt, valid), ("older", ["checksum"])),
        ("bad_ini", (syntax, valid), ("older", ["syntax"])),
        ("bad_retention", (policy, valid), ("older", ["settings"])),
        ("no_valid_copy", (corrupt, policy), ("preserved", ["checksum", "settings"])),
    ]
    results = {}
    for name, pair, expected in cases:
        times = [trial(source, pair, expected) for _ in range(RUNS)]
        results[name] = {
            "verified_outcome": expected[0],
            "rejected_for": expected[1],
            "elapsed_ms": [round(ns / 1e6, 3) for ns in times],
            "median_ms": round(median(times) / 1e6, 3),
        }
    print(json.dumps({
        "completed_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "platform": platform.system(),
        "python": platform.python_version(),
        "fixture": DRILL["FIXTURE"].name,
        "bytes": len(source),
        "trials_per_case": RUNS,
        "verified_trials": len(cases) * RUNS,
        "results": results,
    }, indent=2))


if __name__ == "__main__":
    main()
