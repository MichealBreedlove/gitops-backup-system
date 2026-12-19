# Setup Guide — GitOps Backup System

This guide walks through deploying the backup pipeline on a new node in the homelab cluster.

---

## Prerequisites

| Requirement | Linux | Windows (Jasper) |
|---|---|---|
| Git | `apt install git` | Git for Windows |
| SSH key configured for GitHub | `ssh-keygen` | Git Bash / PuTTY |
| `rsync` | `apt install rsync` | N/A (uses robocopy) |
| `perl` | Usually pre-installed | N/A |
| PowerShell 5.1+ | N/A | Built-in on Win10/11 |

---

## Step 1 — Clone the Repository

Use a private backup repository containing the scripts and workflow. Replace `OWNER/PRIVATE-BACKUP` below with your private repository name. The public project is for source review only.

```bash
# Linux nodes (Nova, Mira, Orin)
git clone git@github.com:OWNER/PRIVATE-BACKUP.git /opt/gitops-backup-work
cd /opt/gitops-backup-work

# Windows (Jasper — run in Git Bash or PowerShell)
git clone git@github.com:OWNER/PRIVATE-BACKUP.git C:\gitops-backup-work
```

---

## Step 2 — Configure SSH Key for Unattended Push

The backup pipeline runs as a cron job / scheduled task and must be able to push to GitHub without interactive authentication.

### Linux

```bash
# Generate a deploy key (no passphrase for unattended operation)
ssh-keygen -t ed25519 -f ~/.ssh/lab_backup_deploy -N "" -C "lab-backup@$(hostname -s)"

# Display the public key — add this to GitHub repo as a deploy key with WRITE access
cat ~/.ssh/lab_backup_deploy.pub

# Configure SSH to use this key for GitHub
cat >> ~/.ssh/config <<EOF
Host github.com
    IdentityFile ~/.ssh/lab_backup_deploy
    IdentitiesOnly yes
EOF

# Test
ssh -T git@github.com
```

### Windows (Jasper)

```powershell
# Generate deploy key
ssh-keygen -t ed25519 -f "$env:USERPROFILE\.ssh\lab_backup_deploy" -N '""' -C "lab-backup@jasper"

# Display public key — add to GitHub with write access
Get-Content "$env:USERPROFILE\.ssh\lab_backup_deploy.pub"

# Add SSH config
Add-Content "$env:USERPROFILE\.ssh\config" @"
Host github.com
    IdentityFile $env:USERPROFILE\.ssh\lab_backup_deploy
    IdentitiesOnly yes
"@

# Test
ssh -T git@github.com
```

> **GitHub deploy key setup:** Go to the repo → Settings → Deploy keys → Add deploy key → paste the `.pub` content → enable "Allow write access".

---

## Step 3 — Make Scripts Executable (Linux Only)

```bash
chmod +x /opt/gitops-backup-work/scripts/*.sh
```

---

## Step 4 — Run a Test Backup Manually

Verify the pipeline works before scheduling it.

### Linux

```bash
NODE_NAME=$(hostname -s)
STAGING=/tmp/lab-backup-test-$$

# Step 1: Collect
/opt/gitops-backup-work/scripts/lab-backup.sh "$NODE_NAME" "$STAGING"

# Step 2: Sanitize
/opt/gitops-backup-work/scripts/lab-sanitize.sh "$STAGING" "$NODE_NAME"

# Step 3: Review the sanitized output before committing
ls -la "$STAGING/$NODE_NAME/"
cat "$STAGING/$NODE_NAME/sanitize-report.json"

# Step 4: Commit and push
/opt/gitops-backup-work/scripts/lab-git-push.sh "$NODE_NAME" "$STAGING" /opt/gitops-backup-work
```

### Windows (Jasper)

```powershell
$staging = "$env:TEMP\lab-backup-test"

# Step 1: Collect
.\scripts\LabBackup.ps1 -NodeName jasper -StagingDir $staging

# Step 2: Sanitize
.\scripts\Sanitize.ps1 -StagingDir $staging -NodeName jasper

# Step 3: Review
Get-Content "$staging\jasper\sanitize-report.json"

# Step 4: Commit and push (manual for now)
git add nodes/jasper/
git commit -m "backup(jasper): manual test run $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ssZ')"
git push
```

---

## Step 5 — Install the Scheduler

### Linux — Systemd Timer

```bash
# Must run as root
sudo /opt/gitops-backup-work/scripts/install_timer.sh \
    /opt/gitops-backup-work \
    $(hostname -s) \
    2

# Verify timer is active
systemctl status lab-backup.timer
systemctl list-timers lab-backup.timer

# Monitor logs
journalctl -u lab-backup -f
```

### Windows — Scheduled Task

```powershell
# Run as Administrator
.\scripts\SetupScheduledTask.ps1 `
    -RepoDir C:\gitops-backup-work `
    -NodeName jasper `
    -Hour 2

# Verify
Get-ScheduledTask -TaskName LabGitOpsBackup | Select-Object TaskName, State
```

---

## Step 6 — Verify Backup Integrity

After the first scheduled run:

```bash
# Linux
/opt/gitops-backup-work/scripts/verify_restore.sh $(hostname -s) /opt/gitops-backup-work

# With restore dry-run simulation
/opt/gitops-backup-work/scripts/verify_restore.sh $(hostname -s) /opt/gitops-backup-work --restore-dry-run
```

---

## Node-Specific Notes

### Nova / Mira / Orin (Proxmox Nodes)

- The backup script auto-detects Proxmox and captures VM/LXC configs from `/etc/pve/`
- VM *disk images* are NOT captured here — those are backed up by Proxmox Backup Server (PBS)
- This backup captures config, network, and service state needed to rebuild the node

### Jasper (GamingPC — Windows)

- Run PowerShell as Administrator for full hardware access
- Docker Desktop must be running for container state to be captured
- WSL distributions are listed but their filesystems are not backed up here

---

## Troubleshooting

| Problem | Cause | Fix |
|---|---|---|
| `Push permission denied` | Deploy key not added | Add `.pub` to GitHub repo deploy keys with write access |
| `Sanitize report not found` | Skipped sanitization step | Always run `lab-sanitize.sh` before `lab-git-push.sh` |
| `No git remote 'origin'` | Repo cloned wrong | `git remote add origin git@github.com:OWNER/PRIVATE-BACKUP.git` |
| CI check fails | Possible match or scanner error | Review the failing step privately and follow the [credential policy](../inventory/creds_policy.md) for a confirmed finding. |
| Timer not firing | Systemd masked | `systemctl unmask lab-backup.timer && systemctl enable --now lab-backup.timer` |
| Windows task not running | Execution policy | `Set-ExecutionPolicy RemoteSigned -Scope LocalMachine` |

---

## Directory Structure After Setup

```
/opt/gitops-backup-work/         (Linux) or C:\gitops-backup-work\  (Windows)
├── scripts/
│   ├── lab-backup.sh            # Linux backup collector
│   ├── lab-sanitize.sh          # Linux sanitizer
│   ├── lab-git-push.sh          # Linux git commit+push
│   ├── install_timer.sh         # Linux systemd timer installer
│   ├── verify_restore.sh        # Restore verification
│   ├── run-backup-pipeline.sh   # Generated wrapper (created by install_timer.sh)
│   ├── LabBackup.ps1            # Windows backup collector
│   ├── Sanitize.ps1             # Windows sanitizer
│   └── SetupScheduledTask.ps1   # Windows task installer
├── nodes/
│   ├── jasper/                  # Windows node backup state
│   ├── nova/                    # Proxmox-1 backup state
│   ├── mira/                    # Proxmox-2 backup state
│   └── orin/                    # Proxmox-3 backup state
├── .github/
│   └── workflows/
│       └── secret-scan.yml      # Push and pull request checks
└── docs/
    ├── setup.md                 # This file
    └── restore.md               # Restore runbook
```
