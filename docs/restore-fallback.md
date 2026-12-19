# When the newest snapshot fails

The recovery test restored an older valid configuration in **20 of 20 fallback trials**. When both candidates failed, all five trials left the original file intact. The key case was a configuration with a matching checksum and a retention period of 15 days. The collector required 14 days, so the test rejected that copy.

## Results from December 19, 2026

Windows, Python 3.12.14, five trials per case. The [recorded output](restore-fallback-results.json) includes every observation, including one 44.747 ms trial in the changed-bytes case.

| Newest snapshot | Second snapshot | Verified outcome | Trials passed | Median elapsed |
| --- | --- | --- | ---: | ---: |
| Valid | Missing | Used newest | 5/5 | 6.425 ms |
| Missing | Valid | Used older | 5/5 | 8.063 ms |
| Changed after checksum | Valid | Used older | 5/5 | 7.921 ms |
| Malformed INI, matching checksum | Valid | Used older | 5/5 | 8.575 ms |
| Wrong retention, matching checksum | Valid | Used older | 5/5 | 7.199 ms |
| Changed after checksum | Wrong retention | Preserved existing file | 5/5 | 3.854 ms |

## What the drill verified

The [script](../tests/restore_fallback.py) builds two candidate paths and one existing file for each trial. It uses the [original restore checks](../tests/restore_drill.py) in an isolated staging directory. A valid file replaces the existing copy only after the byte and settings checks pass. If both candidates fail, recovery stops. Each trial checks the selected version, rejection reasons, final bytes and removal of staged files.

Timing starts before the first attempt and ends after the recovery function returns. It includes rejected attempts, staging, cleanup and the final checksum on successful replacement. It excludes fixture setup and the independent checks that follow. The last row measures the time to stop safely.

## Run locally

From a writable repository checkout with Python 3.12, run this command.

```sh
python -I -B tests/restore_fallback.py
```

Each run prints a fresh JSON summary and exits with an error if a check fails. Expect timing variation. The script only uses disposable directories under `tests/` and the [fictional 142-byte configuration](../tests/fixtures/collector.ini). It reads no live configuration and contacts no host.

This measures local file recovery. It leaves collector startup, data volumes, credentials, backup freshness and live service recovery untested. Before restoring a real service, confirm which version is acceptable, preserve the current state and verify the service responds after recovery.
