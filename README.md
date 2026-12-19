# GitOps configuration backups

I built this project to make configuration changes easier to review and to document how I would rebuild one of the four machines in my Windows and Linux lab. This repository contains the collectors, redaction scripts, automated checks and restore runbook. Keep actual node snapshots in a separate, access-controlled backup repository.

[Portfolio case study](https://www.michealbreedlove.com/case-study-gitops-backups.html) · [Check results](https://github.com/MichealBreedlove/gitops-backup-system/actions/workflows/secret-scan.yml) · [Restore runbook](docs/restore.md)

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

## Recovery targets

I aim to capture configuration changes at least daily and rebuild one node within **30 minutes**. These are targets. Actual recovery depends on the last usable snapshot, the replacement hardware and access to separately stored credentials and data backups.

The [verification script](scripts/verify_restore.sh) checks a snapshot and supports a dry run. To validate a recovery, restore on an isolated machine, check the services against the [runbook](docs/restore.md) and record elapsed time. Application data, VM disks and container volumes need their own backups.
