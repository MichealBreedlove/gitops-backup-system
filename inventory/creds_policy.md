# Credential Policy — GitOps Backup System

This document defines the credential handling policy for the homelab GitOps
backup pipeline. The local sanitizers and the CI workflow support this policy.

---

## Policy Summary

> Keep all credentials, tokens and keys out of every commit, branch and tag.

Three controls help reduce this risk.

| Layer | Control | Where |
|---|---|---|
| 1 | Pre-commit sanitization | `lab-sanitize.sh` / `Sanitize.ps1` |
| 2 | Push and pull request checks | `.github/workflows/secret-scan.yml` |
| 3 | Backup scope limits | Exclude sensitive files from snapshots |

---

## What Is Never Captured

The following file types and data categories are explicitly excluded from all
backup operations:

### File Types Excluded

| Pattern | Reason |
|---|---|
| `*.pem`, `*.key`, `*.p12`, `*.pfx`, `*.jks` | Cryptographic key material |
| `id_rsa`, `id_ed25519`, `id_ecdsa` | SSH private keys |
| `authorized_keys`, `known_hosts` | SSH trust data |
| `.env`, `.env.*` | Environment files with secrets |
| `*secret*`, `*credential*`, `*password*` | Files named after their contents |
| `/etc/shadow`, `/etc/gshadow` | Password hashes |
| `*.token` | Token files |

### Data Fields Redacted

These patterns are removed from any captured file before commit:

| Pattern ID | Pattern | Replacement |
|---|---|---|
| 1 | AWS Access Key IDs (`AKIA...`) | `[REDACTED]-AWS-KEYID` |
| 2 | AWS Secret Access Keys | `[REDACTED]-AWS-SECRET` |
| 3 | GitHub PATs classic (`ghp_...`) | `[REDACTED]-GITHUB-PAT` |
| 4 | GitHub fine-grained PATs (`github_pat_...`) | `[REDACTED]-GITHUB-FGPAT` |
| 5 | OpenAI API keys (`sk-...`) | `[REDACTED]-OPENAI-KEY` |
| 6 | Generic hex tokens (`token = <32+ chars>`) | `[REDACTED]-TOKEN` |
| 7 | Database connection URIs with credentials | `[REDACTED]-DB-URI` |
| 8 | Slack tokens (`xox[baprs]-...`) | `[REDACTED]-SLACK-TOKEN` |
| 9 | PEM private key blocks | `[REDACTED]-PRIVATE-KEY-BLOCK` |
| 10 | Password assignments | `[REDACTED]-PASSWORD` |
| 11 | Generic API key assignments | `[REDACTED]-API-KEY` |

---

## What IS Captured (Sanitized)

The backup captures operational *state* — not secrets:

- **Service inventory** — which systemd units are enabled/running
- **Package lists** — what software is installed
- **Network topology** — interface names, routing tables (IPs preserved by default)
- **Container inventory** — Docker image names, container status
- **Configuration structure** — file paths, non-secret settings
- **Proxmox VM/LXC configs** — VM hardware specs, storage assignments (not disks)

---

## Sanitization Verification

Every backup commit includes a `sanitize-report.json` confirming:
- How many redaction patterns were applied
- That sanitization status is `complete`

After both scans pass, the CI `verify-backup` job checks for this report on pushes whose head commit message starts with `backup(`. Missing reports trigger warnings. Incomplete reports fail the job.

---

## Incident Response

If a CI scan detects a credential in a commit:

1. **Rotate the credential immediately** — do not wait for investigation
2. Identify the sanitization gap (which pattern was missed)
3. Add the pattern to `lab-sanitize.sh` and `Sanitize.ps1`
4. Add the pattern to the CI scan
5. Clean the git history using `git filter-repo` or BFG Repo Cleaner
6. Force-push the cleaned history (admin override required)
7. Document the gap and fix in a post-incident note

**Never assume a committed secret is unexploited just because the repo is private.**

---

## Credential Storage

Actual credentials for the homelab are stored in:

- **Vault / secrets manager** — primary store (not documented here)
- **Physical security** — for hardware-level credentials
- **Never** in this repository, configuration files checked into git, or
  plaintext notes

---

*Last reviewed: 2026-03-29*
