# GitOps configuration backups

I built this project to make configuration changes easier to review and to document how I would rebuild one of the four machines in my Windows and Linux lab. This repository contains the collectors, redaction scripts, automated checks and restore runbook. Keep actual node snapshots in a separate, access-controlled backup repository.

[Portfolio case study](https://www.michealbreedlove.com/case-study-gitops-backups.html) · [Check results](https://github.com/MichealBreedlove/gitops-backup-system/actions/workflows/secret-scan.yml) · [Restore runbook](docs/restore.md)

## What happens when the newest backup is unusable?

[See the 30-trial recovery drill](docs/restore-fallback.md) · [Read the results](docs/restore-fallback-results.json) · [Run the Python test](tests/restore_fallback.py)

I tested a fictional configuration file in disposable directories. In all 20 trials with a bad newest copy, the test recovered the older valid version. In five trials with two bad copies, it left the current file intact. The other five trials checked the healthy path. These timings cover file recovery only.

## Follow one backup

1. **Collect.** The [Linux collector](scripts/lab-backup.sh) and [Windows collector](scripts/LabBackup.ps1) stage configuration and service information locally. The lab uses a [systemd timer](scripts/install_timer.sh) on Linux and a [scheduled task](scripts/SetupScheduledTask.ps1) on Windows.
2. **Redact.** [Bash](scripts/lab-sanitize.sh) and [PowerShell](scripts/Sanitize.ps1) apply exclusions and replace recognized sensitive values before commit. Review the staged changes and the sanitization report before sharing a snapshot.
3. **Record.** The [Linux publishing script](scripts/lab-git-push.sh) checks for a sanitization report, stages one node’s directory and commits a snapshot with a `backup(` prefix. The Git history shows what changed between captures.
4. **Check.** The [GitHub Actions workflow](.github/workflows/secret-scan.yml) runs on branch pushes and pull requests. A push has already reached GitHub when these checks start. Blocking a merge requires the relevant checks to be required on the target branch.

## What the checks cover

| Check | Evidence and limits |
| --- | --- |
| Pattern Secret Scan | Searches eligible files in the checkout for 11 credential patterns. Matches and scanner errors fail the job. The log identifies the check without printing matching lines. |
| TruffleHog Deep Scan | Uses the push or pull request event to select the Git range. A verified credential finding fails the job. |
| Verify Backup Integrity | Runs after both scans pass on pushes whose head commit message starts with `backup(`. Incomplete reports fail the job. Missing sanitization reports and stale timestamps produce warnings. |

The pattern scan uses ripgrep’s default ignore rules and skips Markdown and sanitization reports. The workflow lists the additional pattern-specific exclusions. A successful run only describes what these checks covered. If a job fails, distinguish a finding from a tool error before concluding what happened. Follow the [credential policy](inventory/creds_policy.md) for confirmed exposures.

## Try the file restore drill

The [fixture](tests/fixtures/collector.ini) represents one fictional collector. With the optional `LAB_REDACT_IPS=1` setting, the Linux sanitizer replaces private addresses with a marker. For example, a fictional configuration changes as follows.

| Setting | Before redaction | After redaction |
| --- | --- | --- |
| Collector address | `endpoint = 10.254.251.47` | `endpoint = [IP_REDACTED]` |
| Polling interval | `interval_seconds = 60` | `interval_seconds = 60` |

The drill starts with the redacted file. It never contacts a host or runs the collector. From the repository root, use Python 3.12 with the standard library.

```sh
python -I -B tests/restore_drill.py
```

The [test](tests/restore_drill.py) calculates a reference SHA-256 digest from the fixture before creating any temporary snapshots. It checks the source, copies to a staging file, verifies the contents and settings, renames the file into place and checks the final digest. It then changes the retention period by one digit in the temporary backup. The second attempt must reject the changed file and leave its destination empty. Failure in either case exits with an error.

### Recorded run

On December 19, 2026, five trials on Windows with Python 3.12.16 restored the 142-byte file successfully. All five altered backups were rejected. The median successful restore and verification took **2.227 ms**, with a range of 1.653–2.589 ms. [See the five timings and fixture digest](docs/restore-drill-sample.json) or [check the automated runs](https://github.com/MichealBreedlove/gitops-backup-system/actions/workflows/restore-drill.yml).

The timer covers the successful local restore from source verification through the final checksum. It excludes setup, the corruption test and cleanup. This exercise checks file integrity against a known reference. It leaves recovery of live services, credentials and data volumes untested.

## Recovery targets

I aim to capture configuration changes at least daily and rebuild one node within **30 minutes**. These are targets. Actual recovery depends on the last usable snapshot, the replacement hardware and access to separately stored credentials and data backups.

The [verification script](scripts/verify_restore.sh) checks a snapshot and supports a dry run. To validate a recovery, restore on an isolated machine, check the services against the [runbook](docs/restore.md) and record elapsed time. Application data, VM disks and container volumes need their own backups.
