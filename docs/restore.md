# Restore Runbook — GitOps Backup System

This runbook covers the full procedure for rebuilding a homelab node from a
GitOps backup snapshot. Target rebuild time: **≤ 30 minutes** per node.

---

## Before You Start

1. Identify the target node: `jasper` | `nova` | `mira` | `orin`
2. Clone or pull the latest backup repo
3. Locate the node's backup directory: `nodes/<node-name>/`
4. Read `nodes/<node-name>/metadata.json` — confirm it's the snapshot you want
5. Verify backup integrity before starting:
   ```bash
   ./scripts/verify_restore.sh <node-name> . --restore-dry-run
   ```

---

## Restore Procedure

### Phase 1 — Base OS Install (~10 min)

| Node | Target OS |
|---|---|
| Nova | Debian 12 or Ubuntu 22.04 LTS (check `metadata.json`) |
| Mira | Debian 12 or Ubuntu 22.04 LTS |
| Orin | Debian 12 or Ubuntu 22.04 LTS |
| Jasper | Windows 11 Pro |

1. Boot from ISO / PXE
2. Minimal install — no GUI packages
3. Set hostname to match `nodes/<name>/metadata.json → hostname`
4. Create your user account
5. Enable SSH

---

### Phase 2 — Network Configuration (~5 min)

Reference: `nodes/<node>/network/`

**Linux nodes:**

```bash
# Check what interfaces and addresses existed
cat nodes/<node>/network/interfaces.txt
cat nodes/<node>/network/addresses.txt
cat nodes/<node>/network/routes.txt
```

If the node uses Netplan (Ubuntu):
```bash
# Copy the backed-up netplan config
sudo cp nodes/<node>/network/<config>.yaml /etc/netplan/
sudo netplan apply
```

If using NetworkManager:
```bash
# Restore connection profiles (update passwords first — they were redacted)
sudo cp nodes/<node>/network/*.nmconnection.bak \
    /etc/NetworkManager/system-connections/<name>.nmconnection
sudo chmod 600 /etc/NetworkManager/system-connections/*.nmconnection
sudo nmcli connection reload
```

Verify:
```bash
ip addr show
ip route show
ping 8.8.8.8
```

**Windows (Jasper):**

Reference `nodes/jasper/network/ip-addresses.json` and reconfigure via
Settings → Network & Internet, or PowerShell:
```powershell
# Example static IP restore
New-NetIPAddress -InterfaceAlias "Ethernet" -IPAddress "192.168.x.x" `
    -PrefixLength 24 -DefaultGateway "192.168.x.1"
Set-DnsClientServerAddress -InterfaceAlias "Ethernet" -ServerAddresses "192.168.x.x"
```

---

### Phase 3 — Package Reinstallation (~5–10 min)

**Linux (Debian/Ubuntu):**

```bash
# Install manually-selected packages from backup
sudo apt-get update
sudo apt-get install -y $(cat nodes/<node>/packages/apt-manually-installed.txt | tr '\n' ' ')
```

If the `apt-manually-installed.txt` list is unavailable, use the fuller list:
```bash
# Restore from full dpkg selections
sudo dpkg --set-selections < nodes/<node>/packages/dpkg-selections.txt
sudo apt-get dselect-upgrade -y
```

**Windows (Jasper):**

Reference `nodes/jasper/software/winget-packages.txt` and reinstall:
```powershell
# Review the list first, then reinstall selected apps
Get-Content nodes\jasper\software\winget-packages.txt

# Reinstall a specific app:
winget install --id <AppId> --silent
```

---

### Phase 4 — Configuration Files (~2 min)

**Linux:**

```bash
# SSH daemon config
sudo cp nodes/<node>/configs/sshd_config /etc/ssh/sshd_config
sudo systemctl restart ssh

# Sudo rules
sudo cp nodes/<node>/configs/sudoers /etc/sudoers
[ -d nodes/<node>/configs/sudoers.d ] && \
    sudo cp -r nodes/<node>/configs/sudoers.d/. /etc/sudoers.d/

# Chrony / NTP
[ -f nodes/<node>/configs/chrony.conf ] && \
    sudo cp nodes/<node>/configs/chrony.conf /etc/chrony.conf && \
    sudo systemctl restart chrony

# fstab (review before applying — mount points may differ on new hardware)
# diff nodes/<node>/configs/fstab /etc/fstab
# sudo cp nodes/<node>/configs/fstab /etc/fstab

# Logrotate
[ -d nodes/<node>/configs/logrotate.d ] && \
    sudo cp -r nodes/<node>/configs/logrotate.d/. /etc/logrotate.d/
```

**Windows (Jasper):**

Reference `nodes/jasper/configs/` for:
- `windows-features.json` — re-enable via `Enable-WindowsOptionalFeature`
- `user-env-vars.json` — re-set environment variables (values were redacted; set manually)

---

### Phase 5 — Crontabs and Timers (~1 min)

**Linux:**

```bash
# Root crontab
sudo crontab - < nodes/<node>/crontabs/root-crontab.txt

# /etc/cron.d entries
sudo cp nodes/<node>/crontabs/_etc_cron.d/* /etc/cron.d/ 2>/dev/null || true

# Verify
sudo crontab -l
systemctl list-timers
```

**Windows (Jasper):**

Reference `nodes/jasper/tasks/custom-scheduled-tasks.json` and recreate tasks
via Task Scheduler UI or PowerShell `Register-ScheduledTask`.

---

### Phase 6 — Docker / Containers (~5 min, if applicable)

**Linux (Nova, Mira, Orin):**

```bash
# Reinstall Docker Engine if needed
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker $USER

# Review what was running
cat nodes/<node>/docker/running-containers.json | python3 -m json.tool

# Review compose file locations
cat nodes/<node>/docker/compose-file-paths.txt
# Then pull images and start compose stacks:
# docker compose -f /path/to/docker-compose.yml up -d
```

> Container data volumes must be restored from their respective backup source
> (PBS, ZFS snapshot, or volume backup). The GitOps backup captures metadata only.

**Windows (Jasper):**

Reference `nodes/jasper/docker/` — restart Docker Desktop, then pull and run
containers per `running-containers.json`.

---

### Phase 7 — Proxmox VE Restoration (Nova, Mira, Orin only) (~5 min config)

> **Note:** This phase restores Proxmox *configuration*. VM disk images must
> be restored separately from Proxmox Backup Server (PBS) or ZFS snapshots.

```bash
# Review VM configs
ls nodes/<node>/proxmox/vm-configs/
ls nodes/<node>/proxmox/lxc-configs/

# Copy VM configs back to PVE (after Proxmox is installed)
sudo cp nodes/<node>/proxmox/vm-configs/*.conf /etc/pve/qemu-server/
sudo cp nodes/<node>/proxmox/lxc-configs/*.conf /etc/pve/lxc/

# Restore storage config
sudo cp nodes/<node>/proxmox/storage.cfg /etc/pve/storage.cfg

# Note: corosync.conf should be regenerated by the cluster, not restored directly
# Use: pvecm add <existing-node-IP>
```

Restore VM disks from PBS:
```bash
# List available snapshots on PBS
proxmox-backup-client list --repository <pbs-server>:<datastore>

# Restore a VM
qmrestore <backup-file> <vmid>
```

---

### Phase 8 — Service Enablement (~2 min)

```bash
# Review what services should be enabled
cat nodes/<node>/services/enabled-units.txt

# Re-enable and start custom services
# Example for a few common homelab services:
sudo systemctl enable --now prometheus-node-exporter
sudo systemctl enable --now docker

# Check for any services that failed to start
systemctl --failed
```

---

## Post-Restore Verification

After completing all phases:

```bash
# Run the verify script against the live node
./scripts/verify_restore.sh <node-name> .

# Quick checks
systemctl --failed          # No failed units
docker ps                   # Containers up (if applicable)
ping <gateway-ip>           # Network reachable
ssh <node-ip>               # SSH accessible from another machine
```

For Proxmox nodes:
```bash
pvecm status                # Cluster healthy
pvesh get /nodes            # All nodes visible
```

---

## Rebuild Time Reference

| Phase | Estimated Time |
|---|---|
| OS Install | 10 min |
| Network Config | 5 min |
| Package Install | 5–10 min |
| Config Files | 2 min |
| Crontabs | 1 min |
| Docker/Containers | 5 min |
| Proxmox Config | 5 min |
| Service Enablement | 2 min |
| **Total** | **~30–35 min** |

---

## Recovery from Partial Backup

If the latest backup is partial or corrupt, use git to recover an older snapshot:

```bash
# View backup history for a specific node
git log --oneline -- nodes/<node>/

# Check out an older backup
git show <commit-hash>:nodes/<node>/metadata.json

# Restore files from an older commit
git checkout <commit-hash> -- nodes/<node>/
```

---

## Contact / Escalation

- Repository: [github.com/MichealBreedlove/gitops-backup-work](https://github.com/MichealBreedlove/gitops-backup-work)
- Portfolio: [michealbreedlove.com](https://michealbreedlove.com)
- Case study: [michealbreedlove.com/case-study-gitops-backups.html](https://michealbreedlove.com/case-study-gitops-backups.html)
