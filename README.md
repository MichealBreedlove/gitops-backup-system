# GitOps Backup System

Automated daily backup system for a 4-node infrastructure cluster with CI-enforced secret scanning, credential sanitization, and restore verification.

Part of the infrastructure documented at [michealbreedlove.com](https://michealbreedlove.com).

---

## Overview

Each node in the cluster automatically commits its sanitized state daily. A GitHub Actions CI gate scans every commit for 11 secret patterns and blocks any push containing credentials.

**Key outcomes:**
- 4 nodes backed up daily (Jasper, Nova, Mira, Orin)
- 11 secret patterns enforced via CI gate
- 0 credential leaks since deployment
- 24-hour maximum data loss window
- 30-minute node rebuild time from backup

---

## How It Works

```
┌──────────┐     ┌────────────┐     ┌──────────────┐
│  Node    │────>│  Sanitize  │────>│  Git Commit  │
│ (cron)   │     │  Scripts   │     │  + Push      │
└──────────┘     └────────────┘     └──────┬───────┘
                                           │
                                   ┌───────▼───────┐
                                   │ GitHub Actions │
                                   │ Secret Scan CI │
                                   └───────┬───────┘
                                           │
                                    ┌──────▼──────┐
                                    │  Pass/Fail  │
                                    └─────────────┘
```

1. **Cron trigger** — Each node runs a backup script on schedule
2. **Sanitization** — Scripts strip credentials, tokens, and sensitive paths
3. **Git commit** — Sanitized state pushed to the Lab repository
4. **CI gate** — GitHub Actions workflow scans for 11 secret patterns
5. **Block on failure** — Any match blocks the push and alerts

---

## Secret Patterns Enforced

| Pattern | Description |
|---|---|
| `AKIA[0-9A-Z]{16}` | AWS Access Keys |
| `ghp_[a-zA-Z0-9]{36}` | GitHub Personal Access Tokens |
| `-----BEGIN.*PRIVATE KEY-----` | Private Keys (RSA, EC, etc.) |
| `sk-[a-zA-Z0-9]{48}` | OpenAI API Keys |
| `token.*=.*[a-f0-9]{32,}` | Generic Tokens |
| + 6 additional patterns | Database URIs, Slack tokens, etc. |

---

## Scripts

| Script | Platform | Purpose |
|---|---|---|
| `lab-backup.sh` | Linux | Collect node state |
| `lab-sanitize.sh` | Linux | Strip credentials from collected data |
| `lab-git-push.sh` | Linux | Commit and push to Lab repo |
| `install_timer.sh` | Linux | Install systemd timer for scheduling |
| `LabBackup.ps1` | Windows | Windows node backup |
| `Sanitize.ps1` | Windows | Windows credential stripping |
| `SetupScheduledTask.ps1` | Windows | Install Windows scheduled task |

---

## Restore Process

1. Clone the Lab repository
2. Navigate to the target node's folder (`nodes/<name>/`)
3. Apply configurations per the restore runbook (`docs/runbooks/restore.md`)
4. Verify services are running
5. Run acceptance tests

Documented rebuild time: **~30 minutes** per node.

---

## Security Considerations

- Sanitization runs before any data leaves the node
- CI gate is mandatory — no bypass without admin override
- Credential policy documented in `inventory/creds_policy.md`
- Backup scripts never store or transmit raw credentials

---

## Links

- [Case Study](https://michealbreedlove.com/case-study-gitops-backups.html)
- [AI Cluster Architecture](https://michealbreedlove.com/ai-cluster.html)
- [Portfolio](https://michealbreedlove.com)
- [Lab Repository](https://github.com/MichealBreedlove/Lab)
