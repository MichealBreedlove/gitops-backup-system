#!/usr/bin/env bash
# =============================================================================
# verify_restore.sh — Backup Integrity and Restore Verification
# =============================================================================
# Validates that a backup snapshot is complete and coherent, then performs
# a dry-run restore simulation to estimate rebuild time and surface gaps.
#
# This script is used both:
#   1. After each backup — to verify backup integrity
#   2. Before an actual restore — to validate the backup is usable
#
# Usage:
#   ./verify_restore.sh [NODE_NAME] [REPO_DIR] [--restore-dry-run]
#   NODE_NAME        — node to verify (defaults to hostname -s)
#   REPO_DIR         — path to the gitops-backup-work repo
#   --restore-dry-run — simulate restore steps without applying changes
#
# Exit codes:
#   0 — all checks passed
#   1 — one or more checks failed
#   2 — fatal error (missing input, not a repo, etc.)
#
# Author: Micheal Breedlove
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NODE_NAME="${1:-$(hostname -s)}"
REPO_DIR="${2:-$(dirname "${SCRIPT_DIR}")}"
DRY_RUN=0

# Parse flags
for arg in "$@"; do
    [[ "${arg}" == "--restore-dry-run" ]] && DRY_RUN=1
done

NODES_DIR="${REPO_DIR}/nodes/${NODE_NAME}"
TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
REPORT_FILE="${REPO_DIR}/nodes/${NODE_NAME}/verify-report.json"
VERIFY_LOG="/tmp/verify-restore-${NODE_NAME}-$(date +%Y%m%d%H%M%S).log"

# Counters
PASS_COUNT=0
FAIL_COUNT=0
WARN_COUNT=0

# ---------------------------------------------------------------------------
# Logging / Results
# ---------------------------------------------------------------------------
log() { echo "[${TIMESTAMP}] [$1] ${*:2}" | tee -a "${VERIFY_LOG}"; }
info()   { log "INFO " "$@"; }
warn()   { log "WARN " "$@"; WARN_COUNT=$(( WARN_COUNT + 1 )); }
error()  { log "ERROR" "$@"; FAIL_COUNT=$(( FAIL_COUNT + 1 )); }
pass()   { log "PASS " "$@"; PASS_COUNT=$(( PASS_COUNT + 1 )); }
fatal()  { log "FATAL" "$@"; exit 2; }

# ---------------------------------------------------------------------------
# Check: directory and required files exist
# ---------------------------------------------------------------------------
check_structure() {
    info "--- Checking backup directory structure ---"

    if [ ! -d "${NODES_DIR}" ]; then
        fatal "Node backup directory not found: ${NODES_DIR}"
    fi
    pass "Backup directory exists: ${NODES_DIR}"

    # Required top-level files
    local required_files=(
        "metadata.json"
        "sanitize-report.json"
        "MANIFEST.txt"
    )

    for f in "${required_files[@]}"; do
        if [ -f "${NODES_DIR}/${f}" ]; then
            pass "Required file present: ${f}"
        else
            error "Required file MISSING: ${f}"
        fi
    done

    # Required directories
    local required_dirs=(
        "services"
        "network"
        "packages"
        "crontabs"
        "configs"
    )

    for d in "${required_dirs[@]}"; do
        if [ -d "${NODES_DIR}/${d}" ]; then
            pass "Required directory present: ${d}/"
        else
            error "Required directory MISSING: ${d}/"
        fi
    done
}

# ---------------------------------------------------------------------------
# Check: metadata integrity
# ---------------------------------------------------------------------------
check_metadata() {
    info "--- Checking metadata integrity ---"

    local meta="${NODES_DIR}/metadata.json"
    [ -f "${meta}" ] || { error "metadata.json not found"; return; }

    # Valid JSON
    if command -v python3 &>/dev/null; then
        if python3 -c "import json,sys; json.load(open('${meta}'))" 2>/dev/null; then
            pass "metadata.json is valid JSON"
        else
            error "metadata.json is NOT valid JSON"
            return
        fi
    fi

    # Required fields
    for field in node hostname timestamp os_release kernel; do
        if grep -q "\"${field}\"" "${meta}"; then
            pass "Metadata field present: ${field}"
        else
            warn "Metadata field missing: ${field}"
        fi
    done

    # Check timestamp is recent (within 25 hours)
    local backup_ts
    backup_ts=$(grep -oP '"timestamp":\s*"\K[^"]+' "${meta}" 2>/dev/null || true)
    if [ -n "${backup_ts}" ]; then
        local backup_epoch now_epoch age_hours
        backup_epoch=$(date -d "${backup_ts}" +%s 2>/dev/null || echo 0)
        now_epoch=$(date +%s)
        age_hours=$(( (now_epoch - backup_epoch) / 3600 ))

        if [ "${age_hours}" -le 25 ]; then
            pass "Backup age: ${age_hours}h (within 25h window)"
        elif [ "${age_hours}" -le 48 ]; then
            warn "Backup age: ${age_hours}h (exceeds 24h target but within 48h)"
        else
            error "Backup age: ${age_hours}h — EXCEEDS 48h. Backup pipeline may be broken."
        fi
    else
        warn "Could not parse backup timestamp from metadata.json"
    fi
}

# ---------------------------------------------------------------------------
# Check: sanitization was applied
# ---------------------------------------------------------------------------
check_sanitization() {
    info "--- Checking sanitization report ---"

    local report="${NODES_DIR}/sanitize-report.json"
    [ -f "${report}" ] || { error "sanitize-report.json not found — sanitization may not have run"; return; }

    if grep -q '"status": "complete"' "${report}"; then
        pass "Sanitization report: status=complete"
    else
        error "Sanitization report: status is NOT 'complete'"
    fi

    # Scan for known credential patterns in the backup (post-sanitization check)
    info "Scanning backup for credential leakage..."

    local leak_found=0
    local scan_patterns=(
        "AKIA[0-9A-Z]{16}"
        "ghp_[a-zA-Z0-9]{36}"
        "github_pat_[a-zA-Z0-9_]{82}"
        "sk-[a-zA-Z0-9]{48}"
        "xox[baprs]-[0-9A-Za-z-]{10,}"
        "-----BEGIN.*PRIVATE KEY-----"
    )

    for pattern in "${scan_patterns[@]}"; do
        local matches
        matches=$(grep -rEo "${pattern}" "${NODES_DIR}/" 2>/dev/null | head -5 || true)
        if [ -n "${matches}" ]; then
            error "CREDENTIAL LEAK DETECTED — pattern '${pattern}' found in backup!"
            echo "  Matches: ${matches}" | tee -a "${VERIFY_LOG}"
            leak_found=1
        fi
    done

    if [ "${leak_found}" -eq 0 ]; then
        pass "No credential patterns found in backup (post-sanitization clean)"
    fi
}

# ---------------------------------------------------------------------------
# Check: services inventory
# ---------------------------------------------------------------------------
check_services() {
    info "--- Checking services inventory ---"

    local svc_dir="${NODES_DIR}/services"
    [ -d "${svc_dir}" ] || { error "services/ directory missing"; return; }

    for f in enabled-units.txt active-services.txt; do
        if [ -f "${svc_dir}/${f}" ] && [ -s "${svc_dir}/${f}" ]; then
            local count
            count=$(wc -l < "${svc_dir}/${f}")
            pass "Services/${f}: ${count} entries"
        elif [ -f "${svc_dir}/${f}" ]; then
            warn "Services/${f}: file exists but is empty"
        else
            error "Services/${f}: file missing"
        fi
    done
}

# ---------------------------------------------------------------------------
# Check: network config
# ---------------------------------------------------------------------------
check_network() {
    info "--- Checking network configuration ---"

    local net_dir="${NODES_DIR}/network"
    [ -d "${net_dir}" ] || { error "network/ directory missing"; return; }

    for f in interfaces.txt addresses.txt routes.txt; do
        if [ -f "${net_dir}/${f}" ]; then
            pass "Network/${f}: present"
        else
            warn "Network/${f}: missing"
        fi
    done
}

# ---------------------------------------------------------------------------
# Check: packages
# ---------------------------------------------------------------------------
check_packages() {
    info "--- Checking package manifest ---"

    local pkg_dir="${NODES_DIR}/packages"
    [ -d "${pkg_dir}" ] || { error "packages/ directory missing"; return; }

    local found_packages=0
    for f in dpkg-selections.txt apt-manually-installed.txt rpm-packages.txt; do
        if [ -f "${pkg_dir}/${f}" ] && [ -s "${pkg_dir}/${f}" ]; then
            local count
            count=$(wc -l < "${pkg_dir}/${f}")
            pass "Packages/${f}: ${count} packages listed"
            found_packages=1
        fi
    done

    if [ "${found_packages}" -eq 0 ]; then
        warn "No package manifest found — reinstallation guide will be incomplete"
    fi
}

# ---------------------------------------------------------------------------
# Check: MANIFEST completeness
# ---------------------------------------------------------------------------
check_manifest() {
    info "--- Checking MANIFEST completeness ---"

    local manifest="${NODES_DIR}/MANIFEST.txt"
    [ -f "${manifest}" ] || { error "MANIFEST.txt missing"; return; }

    local manifest_count actual_count
    manifest_count=$(grep -v "^Total files:" "${manifest}" | wc -l)
    actual_count=$(find "${NODES_DIR}" -type f | wc -l)
    # Allow for verify-report.json and verify log not being in manifest
    local delta=$(( actual_count - manifest_count ))

    if [ "${delta}" -le 3 ]; then
        pass "MANIFEST: ${manifest_count} files listed, ${actual_count} actual (delta: ${delta})"
    else
        warn "MANIFEST: ${manifest_count} listed vs ${actual_count} actual (delta: ${delta} — may include new files)"
    fi
}

# ---------------------------------------------------------------------------
# Dry-run restore simulation
# ---------------------------------------------------------------------------
simulate_restore() {
    [ "${DRY_RUN}" -eq 1 ] || return

    info "--- Restore Dry-Run Simulation ---"
    echo ""
    echo "This simulation estimates the steps required to rebuild ${NODE_NAME}."
    echo "No changes are made to the current system."
    echo ""

    local step=0
    local total_time=0

    # Step 1: Install OS
    step=$(( step + 1 ))
    echo "[Step ${step}] Install base OS (Ubuntu 22.04 LTS / Debian 12)"
    local os_name
    os_name=$(grep -oP '"os_release":\s*"\K[^"]+' "${NODES_DIR}/metadata.json" 2>/dev/null || echo "Unknown")
    echo "  OS from backup: ${os_name}"
    echo "  Estimated time: 10 min"
    total_time=$(( total_time + 10 ))

    # Step 2: Network config
    step=$(( step + 1 ))
    echo ""
    echo "[Step ${step}] Restore network configuration"
    if [ -f "${NODES_DIR}/network/addresses.txt" ]; then
        echo "  Interfaces from backup:"
        head -5 "${NODES_DIR}/network/addresses.txt" | sed 's/^/    /'
    fi
    echo "  Estimated time: 5 min"
    total_time=$(( total_time + 5 ))

    # Step 3: Install packages
    step=$(( step + 1 ))
    echo ""
    echo "[Step ${step}] Install packages"
    if [ -f "${NODES_DIR}/packages/apt-manually-installed.txt" ]; then
        local pkg_count
        pkg_count=$(wc -l < "${NODES_DIR}/packages/apt-manually-installed.txt")
        echo "  Packages to install: ${pkg_count}"
        echo "  Command: apt-get install -y \$(cat nodes/${NODE_NAME}/packages/apt-manually-installed.txt)"
    fi
    echo "  Estimated time: 5-10 min"
    total_time=$(( total_time + 7 ))

    # Step 4: Restore configs
    step=$(( step + 1 ))
    echo ""
    echo "[Step ${step}] Restore configuration files"
    local config_count
    config_count=$(find "${NODES_DIR}/configs" -type f 2>/dev/null | wc -l)
    echo "  Config files to restore: ${config_count}"
    echo "  Estimated time: 2 min"
    total_time=$(( total_time + 2 ))

    # Step 5: Restore crontabs
    step=$(( step + 1 ))
    echo ""
    echo "[Step ${step}] Restore crontabs and timers"
    local cron_count
    cron_count=$(find "${NODES_DIR}/crontabs" -type f 2>/dev/null | wc -l)
    echo "  Crontab files: ${cron_count}"
    echo "  Estimated time: 1 min"
    total_time=$(( total_time + 1 ))

    # Step 6: Restore Docker (if applicable)
    if [ -d "${NODES_DIR}/docker" ] && \
       [ -f "${NODES_DIR}/docker/running-containers.json" ] && \
       ! grep -q "docker_not_installed" "${NODES_DIR}/docker/status.txt" 2>/dev/null; then
        step=$(( step + 1 ))
        echo ""
        echo "[Step ${step}] Restore Docker containers"
        local container_count
        container_count=$(grep -c "}" "${NODES_DIR}/docker/running-containers.json" 2>/dev/null || echo 0)
        echo "  Containers to restore: ${container_count}"
        echo "  Estimated time: 5 min"
        total_time=$(( total_time + 5 ))
    fi

    # Step 7: Proxmox (if applicable)
    if [ -d "${NODES_DIR}/proxmox" ] && find "${NODES_DIR}/proxmox" -name "*.conf" | grep -q .; then
        step=$(( step + 1 ))
        echo ""
        echo "[Step ${step}] Restore Proxmox VM/LXC configurations"
        local vm_count
        vm_count=$(find "${NODES_DIR}/proxmox/vm-configs" -name "*.conf" 2>/dev/null | wc -l)
        local lxc_count
        lxc_count=$(find "${NODES_DIR}/proxmox/lxc-configs" -name "*.conf" 2>/dev/null | wc -l)
        echo "  VMs: ${vm_count}, LXC containers: ${lxc_count}"
        echo "  Note: VM disk images must be restored from PBS or ZFS snapshot separately"
        echo "  Estimated time: 5 min (config only)"
        total_time=$(( total_time + 5 ))
    fi

    # Step 8: Re-enable services
    step=$(( step + 1 ))
    echo ""
    echo "[Step ${step}] Enable and start services"
    if [ -f "${NODES_DIR}/services/enabled-units.txt" ]; then
        local svc_count
        svc_count=$(wc -l < "${NODES_DIR}/services/enabled-units.txt")
        echo "  Services to enable: ${svc_count}"
    fi
    echo "  Estimated time: 2 min"
    total_time=$(( total_time + 2 ))

    echo ""
    echo "=== Dry-Run Summary ==="
    echo "Steps:          ${step}"
    echo "Estimated time: ~${total_time} minutes"
    echo ""
    echo "Target SLO: 30 minutes"
    if [ "${total_time}" -le 30 ]; then
        pass "Estimated restore time (${total_time} min) is within the 30-minute SLO"
    else
        warn "Estimated restore time (${total_time} min) EXCEEDS the 30-minute SLO — consider optimizing"
    fi

    echo ""
    echo "For full restore instructions: docs/restore.md"
}

# ---------------------------------------------------------------------------
# Write JSON report
# ---------------------------------------------------------------------------
write_report() {
    local overall_status="PASS"
    [ "${FAIL_COUNT}" -gt 0 ] && overall_status="FAIL"
    [ "${FAIL_COUNT}" -eq 0 ] && [ "${WARN_COUNT}" -gt 0 ] && overall_status="WARN"

    cat > "${REPORT_FILE}" <<EOF
{
  "node": "${NODE_NAME}",
  "timestamp": "${TIMESTAMP}",
  "overall_status": "${overall_status}",
  "checks_passed": ${PASS_COUNT},
  "checks_failed": ${FAIL_COUNT},
  "checks_warned": ${WARN_COUNT},
  "dry_run": ${DRY_RUN},
  "log_file": "${VERIFY_LOG}"
}
EOF
    info "Verification report: ${REPORT_FILE}"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    info "=== Restore Verification Starting: ${NODE_NAME} ==="

    check_structure
    check_metadata
    check_sanitization
    check_services
    check_network
    check_packages
    check_manifest
    simulate_restore
    write_report

    echo ""
    echo "=== Verification Summary ==="
    echo "PASS:  ${PASS_COUNT}"
    echo "WARN:  ${WARN_COUNT}"
    echo "FAIL:  ${FAIL_COUNT}"
    echo ""

    if [ "${FAIL_COUNT}" -gt 0 ]; then
        error "=== VERIFICATION FAILED: ${FAIL_COUNT} check(s) failed ==="
        exit 1
    elif [ "${WARN_COUNT}" -gt 0 ]; then
        warn "=== VERIFICATION PASSED WITH WARNINGS: ${WARN_COUNT} warning(s) ==="
        exit 0
    else
        pass "=== VERIFICATION PASSED: all checks clean ==="
        exit 0
    fi
}

main "$@"
