#!/usr/bin/env bash
# =============================================================================
# lab-backup.sh — GitOps Node State Collector
# =============================================================================
# Collects the full operational state of a homelab node and writes it to
# structured output directories for sanitization and git commit.
#
# Nodes: Jasper (GamingPC), Nova (Proxmox-1), Mira (Proxmox-2), Orin (Proxmox-3)
#
# Usage:
#   ./lab-backup.sh [NODE_NAME] [OUTPUT_DIR]
#   NODE_NAME defaults to $(hostname -s)
#   OUTPUT_DIR defaults to /tmp/lab-backup-staging
#
# Author: Micheal Breedlove
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
NODE_NAME="${1:-$(hostname -s)}"
STAGING_DIR="${2:-/tmp/lab-backup-staging}"
TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
BACKUP_DIR="${STAGING_DIR}/${NODE_NAME}"
LOG_FILE="${STAGING_DIR}/backup.log"

# Known nodes in this cluster
KNOWN_NODES=("jasper" "nova" "mira" "orin")

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
log() {
    local level="$1"
    shift
    echo "[${TIMESTAMP}] [${level}] $*" | tee -a "${LOG_FILE}"
}

info()  { log "INFO " "$@"; }
warn()  { log "WARN " "$@"; }
error() { log "ERROR" "$@"; }

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------
setup_staging() {
    mkdir -p \
        "${BACKUP_DIR}/services" \
        "${BACKUP_DIR}/docker" \
        "${BACKUP_DIR}/network" \
        "${BACKUP_DIR}/packages" \
        "${BACKUP_DIR}/crontabs" \
        "${BACKUP_DIR}/proxmox" \
        "${BACKUP_DIR}/configs"

    # Write metadata
    cat > "${BACKUP_DIR}/metadata.json" <<EOF
{
  "node": "${NODE_NAME}",
  "hostname": "$(hostname -f 2>/dev/null || hostname)",
  "timestamp": "${TIMESTAMP}",
  "os_release": "$(grep PRETTY_NAME /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"' || echo 'unknown')",
  "kernel": "$(uname -r)",
  "uptime": "$(uptime -p 2>/dev/null || uptime)",
  "backup_script_version": "1.0.0"
}
EOF
    info "Staging directory ready: ${BACKUP_DIR}"
}

# ---------------------------------------------------------------------------
# Systemd Services
# ---------------------------------------------------------------------------
collect_services() {
    info "Collecting systemd service state..."

    # All enabled units
    systemctl list-unit-files --state=enabled --no-legend --no-pager 2>/dev/null \
        > "${BACKUP_DIR}/services/enabled-units.txt" || true

    # Currently active services
    systemctl list-units --type=service --state=active --no-legend --no-pager 2>/dev/null \
        > "${BACKUP_DIR}/services/active-services.txt" || true

    # Failed units (important for restore validation)
    systemctl list-units --state=failed --no-legend --no-pager 2>/dev/null \
        > "${BACKUP_DIR}/services/failed-units.txt" || true

    # Timers
    systemctl list-timers --all --no-legend --no-pager 2>/dev/null \
        > "${BACKUP_DIR}/services/timers.txt" || true

    # User-installed service files (not package-managed)
    if [ -d /etc/systemd/system ]; then
        find /etc/systemd/system -maxdepth 2 -name "*.service" -o -name "*.timer" \
            2>/dev/null | sort > "${BACKUP_DIR}/services/custom-unit-files.txt" || true
    fi

    info "Service state collected."
}

# ---------------------------------------------------------------------------
# Docker / Container State
# ---------------------------------------------------------------------------
collect_docker() {
    if ! command -v docker &>/dev/null; then
        info "Docker not found on ${NODE_NAME}, skipping container collection."
        echo "docker_not_installed" > "${BACKUP_DIR}/docker/status.txt"
        return
    fi

    info "Collecting Docker state..."

    # Running containers
    docker ps --format '{{json .}}' 2>/dev/null \
        > "${BACKUP_DIR}/docker/running-containers.json" || true

    # All containers (including stopped)
    docker ps -a --format '{{json .}}' 2>/dev/null \
        > "${BACKUP_DIR}/docker/all-containers.json" || true

    # Images
    docker images --format '{{json .}}' 2>/dev/null \
        > "${BACKUP_DIR}/docker/images.json" || true

    # Volumes
    docker volume ls --format '{{json .}}' 2>/dev/null \
        > "${BACKUP_DIR}/docker/volumes.json" || true

    # Networks
    docker network ls --format '{{json .}}' 2>/dev/null \
        > "${BACKUP_DIR}/docker/networks.json" || true

    # Compose files — capture paths but not content (content sanitized separately)
    find /opt /srv /home /root -name "docker-compose.yml" -o -name "docker-compose.yaml" \
        -o -name "compose.yml" -o -name "compose.yaml" 2>/dev/null | sort \
        > "${BACKUP_DIR}/docker/compose-file-paths.txt" || true

    # Docker daemon config (sanitized by lab-sanitize.sh)
    if [ -f /etc/docker/daemon.json ]; then
        cp /etc/docker/daemon.json "${BACKUP_DIR}/docker/daemon.json" || true
    fi

    info "Docker state collected."
}

# ---------------------------------------------------------------------------
# Network Configuration
# ---------------------------------------------------------------------------
collect_network() {
    info "Collecting network configuration..."

    # Interface listing
    ip -brief link show 2>/dev/null \
        > "${BACKUP_DIR}/network/interfaces.txt" || true

    # IP addresses (IPs will be sanitized downstream)
    ip -brief addr show 2>/dev/null \
        > "${BACKUP_DIR}/network/addresses.txt" || true

    # Routing table
    ip route show 2>/dev/null \
        > "${BACKUP_DIR}/network/routes.txt" || true

    # DNS config
    if [ -f /etc/resolv.conf ]; then
        cp /etc/resolv.conf "${BACKUP_DIR}/network/resolv.conf" || true
    fi

    # Netplan configs (Ubuntu)
    if [ -d /etc/netplan ]; then
        find /etc/netplan -name "*.yaml" -exec cp {} "${BACKUP_DIR}/network/" \; 2>/dev/null || true
    fi

    # NetworkManager connections (config only, no secrets)
    if [ -d /etc/NetworkManager/system-connections ]; then
        for f in /etc/NetworkManager/system-connections/*.nmconnection; do
            [ -f "$f" ] || continue
            # Copy but mark for sanitization
            cp "$f" "${BACKUP_DIR}/network/$(basename "$f").bak" 2>/dev/null || true
        done
    fi

    # Firewall rules
    if command -v iptables &>/dev/null; then
        iptables-save 2>/dev/null \
            > "${BACKUP_DIR}/network/iptables-rules.txt" || true
    fi

    if command -v ufw &>/dev/null; then
        ufw status verbose 2>/dev/null \
            > "${BACKUP_DIR}/network/ufw-status.txt" || true
    fi

    # Hosts file
    cp /etc/hosts "${BACKUP_DIR}/network/hosts" 2>/dev/null || true

    info "Network configuration collected."
}

# ---------------------------------------------------------------------------
# Installed Packages
# ---------------------------------------------------------------------------
collect_packages() {
    info "Collecting installed package list..."

    if command -v dpkg &>/dev/null; then
        # Debian/Ubuntu — explicitly installed packages
        dpkg --get-selections 2>/dev/null \
            > "${BACKUP_DIR}/packages/dpkg-selections.txt" || true
        apt-mark showmanual 2>/dev/null \
            > "${BACKUP_DIR}/packages/apt-manually-installed.txt" || true

    elif command -v rpm &>/dev/null; then
        rpm -qa --queryformat '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null \
            | sort > "${BACKUP_DIR}/packages/rpm-packages.txt" || true
    fi

    # Snap packages
    if command -v snap &>/dev/null; then
        snap list 2>/dev/null \
            > "${BACKUP_DIR}/packages/snap-packages.txt" || true
    fi

    # Flatpak
    if command -v flatpak &>/dev/null; then
        flatpak list 2>/dev/null \
            > "${BACKUP_DIR}/packages/flatpak-packages.txt" || true
    fi

    # Python pip packages (system-level)
    if command -v pip3 &>/dev/null; then
        pip3 list --format=freeze 2>/dev/null \
            > "${BACKUP_DIR}/packages/pip3-packages.txt" || true
    fi

    info "Package list collected."
}

# ---------------------------------------------------------------------------
# Crontabs
# ---------------------------------------------------------------------------
collect_crontabs() {
    info "Collecting crontabs..."

    # Root crontab
    crontab -l 2>/dev/null \
        > "${BACKUP_DIR}/crontabs/root-crontab.txt" || \
        echo "# (no root crontab)" > "${BACKUP_DIR}/crontabs/root-crontab.txt"

    # /etc/cron.d and /etc/cron.daily etc.
    for cron_dir in /etc/cron.d /etc/cron.daily /etc/cron.weekly /etc/cron.monthly /etc/crontab; do
        if [ -e "${cron_dir}" ]; then
            dest_name="$(echo "${cron_dir}" | tr '/' '_')"
            if [ -d "${cron_dir}" ]; then
                ls -la "${cron_dir}" > "${BACKUP_DIR}/crontabs/${dest_name}.txt" 2>/dev/null || true
                cp -r "${cron_dir}/." "${BACKUP_DIR}/crontabs/${dest_name}/" 2>/dev/null || \
                    mkdir -p "${BACKUP_DIR}/crontabs/${dest_name}"
            else
                cp "${cron_dir}" "${BACKUP_DIR}/crontabs/${dest_name}" 2>/dev/null || true
            fi
        fi
    done

    # User crontabs (non-system users)
    if [ -d /var/spool/cron/crontabs ]; then
        for ufile in /var/spool/cron/crontabs/*; do
            [ -f "$ufile" ] || continue
            uname_from_file="$(basename "$ufile")"
            cp "$ufile" "${BACKUP_DIR}/crontabs/user-${uname_from_file}.txt" 2>/dev/null || true
        done
    fi

    info "Crontabs collected."
}

# ---------------------------------------------------------------------------
# Proxmox-specific State (Nova, Mira, Orin)
# ---------------------------------------------------------------------------
collect_proxmox() {
    if ! command -v pvesh &>/dev/null && ! [ -f /etc/pve/datacenter.cfg ]; then
        info "Proxmox not detected on ${NODE_NAME}, skipping PVE collection."
        return
    fi

    info "Collecting Proxmox VE state..."

    # VM and LXC configuration (sanitized downstream)
    if [ -d /etc/pve/qemu-server ]; then
        cp -r /etc/pve/qemu-server/ "${BACKUP_DIR}/proxmox/vm-configs/" 2>/dev/null || true
    fi
    if [ -d /etc/pve/lxc ]; then
        cp -r /etc/pve/lxc/ "${BACKUP_DIR}/proxmox/lxc-configs/" 2>/dev/null || true
    fi

    # Datacenter and node config
    for cfg in /etc/pve/datacenter.cfg /etc/pve/corosync.conf; do
        [ -f "$cfg" ] && cp "$cfg" "${BACKUP_DIR}/proxmox/" 2>/dev/null || true
    done

    # Storage config
    [ -f /etc/pve/storage.cfg ] && \
        cp /etc/pve/storage.cfg "${BACKUP_DIR}/proxmox/storage.cfg" 2>/dev/null || true

    # Cluster node status via pvesh (if available)
    if command -v pvesh &>/dev/null; then
        pvesh get /cluster/status --output-format json 2>/dev/null \
            > "${BACKUP_DIR}/proxmox/cluster-status.json" || true
        pvesh get /nodes 2>/dev/null \
            > "${BACKUP_DIR}/proxmox/nodes.json" || true
        pvesh get /storage --output-format json 2>/dev/null \
            > "${BACKUP_DIR}/proxmox/storage-status.json" || true
    fi

    # PBS client config (Proxmox Backup Server targets)
    if [ -d /etc/proxmox-backup ]; then
        cp -r /etc/proxmox-backup/ "${BACKUP_DIR}/proxmox/pbs-client/" 2>/dev/null || true
    fi

    info "Proxmox state collected."
}

# ---------------------------------------------------------------------------
# Key Configuration Files
# ---------------------------------------------------------------------------
collect_configs() {
    info "Collecting key configuration files..."

    # SSH config (not keys — keys are never captured)
    if [ -f /etc/ssh/sshd_config ]; then
        grep -v -E '(HostKey|AuthorizedKeysFile)' /etc/ssh/sshd_config \
            > "${BACKUP_DIR}/configs/sshd_config" 2>/dev/null || true
    fi

    # Sudo rules
    if [ -f /etc/sudoers ]; then
        cp /etc/sudoers "${BACKUP_DIR}/configs/sudoers" 2>/dev/null || true
    fi
    if [ -d /etc/sudoers.d ]; then
        cp -r /etc/sudoers.d/ "${BACKUP_DIR}/configs/sudoers.d/" 2>/dev/null || true
    fi

    # Locale and timezone
    [ -f /etc/locale.conf ] && cp /etc/locale.conf "${BACKUP_DIR}/configs/" 2>/dev/null || true
    [ -f /etc/timezone ]    && cp /etc/timezone    "${BACKUP_DIR}/configs/" 2>/dev/null || true

    # NTP / Chrony
    [ -f /etc/chrony/chrony.conf ]  && cp /etc/chrony/chrony.conf  "${BACKUP_DIR}/configs/" 2>/dev/null || true
    [ -f /etc/chrony.conf ]         && cp /etc/chrony.conf          "${BACKUP_DIR}/configs/" 2>/dev/null || true

    # Node exporter / Prometheus scrape config
    [ -f /etc/default/prometheus-node-exporter ] && \
        cp /etc/default/prometheus-node-exporter "${BACKUP_DIR}/configs/" 2>/dev/null || true

    # Logrotate
    [ -d /etc/logrotate.d ] && \
        cp -r /etc/logrotate.d/ "${BACKUP_DIR}/configs/logrotate.d/" 2>/dev/null || true

    # Fstab (for mount point documentation)
    [ -f /etc/fstab ] && cp /etc/fstab "${BACKUP_DIR}/configs/fstab" 2>/dev/null || true

    info "Configuration files collected."
}

# ---------------------------------------------------------------------------
# Hardware / System Info
# ---------------------------------------------------------------------------
collect_hardware() {
    info "Collecting hardware/system info..."

    # CPU info
    lscpu 2>/dev/null > "${BACKUP_DIR}/system-info.txt" || true
    echo "---" >> "${BACKUP_DIR}/system-info.txt"

    # Memory
    free -h 2>/dev/null >> "${BACKUP_DIR}/system-info.txt" || true
    echo "---" >> "${BACKUP_DIR}/system-info.txt"

    # Disk layout
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>/dev/null \
        >> "${BACKUP_DIR}/system-info.txt" || true
    echo "---" >> "${BACKUP_DIR}/system-info.txt"

    # PCI devices (useful for GPU/NIC documentation)
    lspci 2>/dev/null >> "${BACKUP_DIR}/system-info.txt" || true

    info "Hardware info collected."
}

# ---------------------------------------------------------------------------
# Manifest — list everything captured
# ---------------------------------------------------------------------------
write_manifest() {
    info "Writing backup manifest..."
    find "${BACKUP_DIR}" -type f | sort \
        > "${BACKUP_DIR}/MANIFEST.txt"
    echo "Total files: $(wc -l < "${BACKUP_DIR}/MANIFEST.txt")" >> "${BACKUP_DIR}/MANIFEST.txt"
    info "Manifest written."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    info "=== Lab Backup Starting: ${NODE_NAME} ==="

    # Validate node name
    local valid=0
    for n in "${KNOWN_NODES[@]}"; do
        [[ "${NODE_NAME,,}" == "${n}" ]] && valid=1 && break
    done
    if [ "${valid}" -eq 0 ]; then
        warn "Node '${NODE_NAME}' not in known list: ${KNOWN_NODES[*]}. Proceeding anyway."
    fi

    setup_staging
    collect_services
    collect_docker
    collect_network
    collect_packages
    collect_crontabs
    collect_proxmox
    collect_configs
    collect_hardware
    write_manifest

    info "=== Lab Backup Complete: ${BACKUP_DIR} ==="
    echo "${BACKUP_DIR}"
}

main "$@"
