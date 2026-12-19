"""Exercise an isolated config restore using only the bundled synthetic data."""

import configparser
import hashlib
import json
import platform
from datetime import datetime, timezone
from pathlib import Path
from shutil import copyfile
from statistics import median
from tempfile import TemporaryDirectory
from time import perf_counter_ns


FIXTURE = Path(__file__).parent / "fixtures" / "collector.ini"
RUNS = 5


class IntegrityError(Exception):
    """The snapshot or restored copy differs from the expected bytes."""


def verify(path, digest):
    if hashlib.sha256(path.read_bytes()).digest() != digest:
        raise IntegrityError("Configuration checksum mismatch")


def restore(snapshot, destination, digest):
    """Publish a restored copy only after checking its bytes and settings."""
    verify(snapshot, digest)
    staged = destination.with_suffix(".partial")
    copyfile(snapshot, staged)
    verify(staged, digest)
    settings = configparser.ConfigParser()
    with staged.open(encoding="utf-8") as config:
        settings.read_file(config)
    if (settings["collector"]["endpoint"] != "[IP_REDACTED]"
            or settings.getint("collector", "interval_seconds") != 60
            or settings.getint("storage", "retention_days") != 14):
        raise ValueError("Unexpected collector settings")
    staged.rename(destination)


def trial(source, digest):
    with TemporaryDirectory(prefix="restore-drill-") as tmp:
        root = Path(tmp)
        snapshot = root / "backup" / "configs" / "collector.ini"
        snapshot.parent.mkdir(parents=True)
        snapshot.write_bytes(source)
        destination = root / "restored" / "collector.ini"
        destination.parent.mkdir()

        start = perf_counter_ns()
        restore(snapshot, destination, digest)
        verify(destination, digest)
        elapsed_ns = perf_counter_ns() - start

        # Change one byte in the temporary backup. Never touch the fixture.
        altered = source.replace(b"retention_days = 14", b"retention_days = 15")
        if altered == source:
            raise AssertionError("Expected to change the retention setting")
        snapshot.write_bytes(altered)
        rejected = root / "rejected" / "collector.ini"
        rejected.parent.mkdir()
        try:
            restore(snapshot, rejected, digest)
        except IntegrityError:
            if any(rejected.parent.iterdir()):
                raise AssertionError("Corrupt backup left output behind")
        else:
            raise AssertionError("Corrupt backup passed the integrity check")
        return elapsed_ns


def main():
    # Canonicalize Windows checkout line endings before building snapshots.
    source = FIXTURE.read_bytes().replace(b"\r\n", b"\n")
    digest = hashlib.sha256(source).digest()
    trials = [trial(source, digest) for _ in range(RUNS)]
    print(json.dumps({
        "completed_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "platform": platform.system(),
        "python": platform.python_version(),
        "fixture": FIXTURE.name,
        "bytes": len(source),
        "sha256": digest.hex(),
        "restores_verified": len(trials),
        "corrupted_snapshots_rejected": len(trials),
        "restore_and_verify_ms": [round(t / 1e6, 3) for t in trials],
        "median_ms": round(median(trials) / 1e6, 3),
    }, indent=2))


if __name__ == "__main__":
    main()
