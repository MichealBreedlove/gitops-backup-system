#!/usr/bin/env bash
# =============================================================================
# lab-sanitize.sh — Credential and Secret Sanitizer
# =============================================================================
# Strips credentials, tokens, private keys, IP addresses, and other sensitive
# data from backup staging directories BEFORE any git commit occurs.
#
# This script must run between lab-backup.sh and lab-git-push.sh.
# It is the last line of defense before data enters the git history.
#
# Usage:
#   ./lab-sanitize.sh [STAGING_DIR] [NODE_NAME]
#   STAGING_DIR defaults to /tmp/lab-backup-staging
#   NODE_NAME defaults to $(hostname -s)
#
# Author: Micheal Breedlove
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
STAGING_DIR="${1:-/tmp/lab-backup-staging}"
NODE_NAME="${2:-$(hostname -s)}"
BACKUP_DIR="${STAGING_DIR}/${NODE_NAME}"
TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SANITIZE_LOG="${STAGING_DIR}/sanitize.log"
REDACTION_MARKER="[REDACTED]"
IP_MARKER="[IP_REDACTED]"

# Track how many substitutions were made
REDACTION_COUNT=0

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
log() { echo "[${TIMESTAMP}] [$1] ${*:2}" | tee -a "${SANITIZE_LOG}"; }
info()  { log "INFO " "$@"; }
warn()  { log "WARN " "$@"; }
error() { log "ERROR" "$@"; }

# ---------------------------------------------------------------------------
# Redaction Patterns
# ---------------------------------------------------------------------------
# Each entry: "DESCRIPTION|REGEX_PATTERN|REPLACEMENT"
# Patterns align with the 11 enforced in the CI gate secret-scan.yml

declare -a PATTERNS=(
    # 1. AWS Access Key IDs
    "AWS_ACCESS_KEY|AKIA[0-9A-Z]{16}|${REDACTION_MARKER}-AWS-KEYID"

    # 2. AWS Secret Access Keys
    "AWS_SECRET_KEY|[Aa][Ww][Ss]_[Ss][Ee][Cc][Rr][Ee][Tt]_?[Aa][Cc][Cc][Ee][Ss][Ss]_?[Kk][Ee][Yy][[:space:]]*[=:][[:space:]]*[A-Za-z0-9/+=]{40}|${REDACTION_MARKER}-AWS-SECRET"

    # 3. GitHub Personal Access Tokens (classic)
    "GITHUB_PAT|ghp_[a-zA-Z0-9]{36}|${REDACTION_MARKER}-GITHUB-PAT"

    # 4. GitHub Fine-grained PATs
    "GITHUB_FGPAT|github_pat_[a-zA-Z0-9_]{82}|${REDACTION_MARKER}-GITHUB-FGPAT"

    # 5. OpenAI API keys
    "OPENAI_KEY|sk-[a-zA-Z0-9]{48}|${REDACTION_MARKER}-OPENAI-KEY"

    # 6. Generic bearer / auth tokens (32+ hex chars after = or :)
    "GENERIC_TOKEN|[Tt]oken[[:space:]]*[=:][[:space:]]*[a-f0-9]{32,}|${REDACTION_MARKER}-TOKEN"

    # 7. Database connection URIs
    "DB_URI|[a-z]+://[^[:space:]]*:[^@[:space:]]+@[^[:space:]]+|${REDACTION_MARKER}-DB-URI"

    # 8. Slack tokens
    "SLACK_TOKEN|xox[baprs]-[0-9A-Za-z-]{10,}|${REDACTION_MARKER}-SLACK-TOKEN"

    # 9. Private keys (PEM headers)
    "PRIVATE_KEY_HEADER|-----BEGIN (RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----|${REDACTION_MARKER}-PRIVATE-KEY-BLOCK"

    # 10. Password fields in config files
    "PASSWORD_FIELD|[Pp]assword[[:space:]]*[=:][[:space:]]*[^[:space:]#\n]{6,}|${REDACTION_MARKER}-PASSWORD"

    # 11. Generic API key assignments
    "GENERIC_API_KEY|[Aa][Pp][Ii]_?[Kk][Ee][Yy][[:space:]]*[=:][[:space:]]*[A-Za-z0-9_\-]{16,}|${REDACTION_MARKER}-API-KEY"
)

# ---------------------------------------------------------------------------
# Files / Directories to always exclude from the backup entirely
# ---------------------------------------------------------------------------
EXCLUDED_PATHS=(
    "*.pem"
    "*.key"
    "*.p12"
    "*.pfx"
    "*.jks"
    ".env"
    ".env.*"
    "id_rsa"
    "id_ed25519"
    "id_ecdsa"
    "authorized_keys"
    "known_hosts"
    "*.token"
    "*secret*"
    "*credential*"
    "shadow"
    "gshadow"
    "passwd"     # /etc/passwd is safe but avoid shadow
)

# ---------------------------------------------------------------------------
# Helper: apply all redaction patterns to a single file (in-place)
# ---------------------------------------------------------------------------
sanitize_file() {
    local file="$1"
    local changes=0

    # Skip binary files
    if file "${file}" 2>/dev/null | grep -qE '(binary|ELF|executable|archive)'; then
        warn "Skipping binary file: ${file}"
        return
    fi

    # Skip empty files
    [ -s "${file}" ] || return

    for pattern_entry in "${PATTERNS[@]}"; do
        local desc regex replacement
        desc="${pattern_entry%%|*}"
        regex="${pattern_entry#*|}"
        regex="${regex%|*}"
        replacement="${pattern_entry##*|}"

        # Count matches before replacement
        local match_count
        match_count=$(grep -cEo "${regex}" "${file}" 2>/dev/null || true)

        if [ "${match_count}" -gt 0 ]; then
            # Use perl for reliable in-place regex (handles complex patterns better than sed)
            perl -i -pe "s/${regex}/${replacement}/g" "${file}" 2>/dev/null || \
                sed -i "s/${regex}/${replacement}/g" "${file}" 2>/dev/null || true

            info "  [${desc}] Redacted ${match_count} match(es) in $(basename "${file}")"
            changes=$(( changes + match_count ))
            REDACTION_COUNT=$(( REDACTION_COUNT + match_count ))
        fi
    done

    return 0
}

# ---------------------------------------------------------------------------
# Sanitize: Private key blocks (multi-line — requires special handling)
# ---------------------------------------------------------------------------
sanitize_private_key_blocks() {
    local file="$1"
    [ -s "${file}" ] || return

    if grep -q "BEGIN.*PRIVATE KEY" "${file}" 2>/dev/null; then
        perl -i -0pe 's/-----BEGIN (?:RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----.*?-----END (?:RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----/[REDACTED-PRIVATE-KEY-BLOCK]/gs' \
            "${file}" 2>/dev/null || true
        info "  [PRIVATE_KEY_BLOCK] Redacted key block in $(basename "${file}")"
        REDACTION_COUNT=$(( REDACTION_COUNT + 1 ))
    fi
}

# ---------------------------------------------------------------------------
# Sanitize: Remove excluded files
# ---------------------------------------------------------------------------
remove_excluded_files() {
    info "Removing excluded sensitive file types..."

    for pattern in "${EXCLUDED_PATHS[@]}"; do
        while IFS= read -r -d '' fpath; do
            warn "Removing excluded file: ${fpath}"
            rm -f "${fpath}"
        done < <(find "${BACKUP_DIR}" -name "${pattern}" -print0 2>/dev/null)
    done
}

# ---------------------------------------------------------------------------
# Sanitize: Internal IPs (RFC 1918 — keep them for restore context but mark)
# Note: We preserve IPs for restore accuracy; operators can enable full
# redaction by setting LAB_REDACT_IPS=1
# ---------------------------------------------------------------------------
sanitize_ips() {
    if [ "${LAB_REDACT_IPS:-0}" != "1" ]; then
        info "IP sanitization disabled (set LAB_REDACT_IPS=1 to enable)."
        return
    fi

    info "Sanitizing RFC 1918 IP addresses..."

    find "${BACKUP_DIR}" -type f | while IFS= read -r file; do
        file "${file}" 2>/dev/null | grep -qE '(binary|ELF)' && continue
        [ -s "${file}" ] || continue

        # 10.x.x.x, 172.16-31.x.x, 192.168.x.x
        perl -i -pe \
            's/\b(10\.\d{1,3}\.\d{1,3}\.\d{1,3}|172\.(1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3})\b/[IP_REDACTED]/g' \
            "${file}" 2>/dev/null || true
    done
}

# ---------------------------------------------------------------------------
# Sanitize: Proxmox VM configs — remove storage passwords and auth tokens
# ---------------------------------------------------------------------------
sanitize_proxmox_configs() {
    local pve_dir="${BACKUP_DIR}/proxmox"
    [ -d "${pve_dir}" ] || return

    info "Sanitizing Proxmox configuration files..."

    find "${pve_dir}" -type f | while IFS= read -r file; do
        # Remove lines with auth tokens or passwords in PVE configs
        sed -i '/^\s*token[[:space:]]*=/d' "${file}" 2>/dev/null || true
        sed -i '/^\s*password[[:space:]]*=/d' "${file}" 2>/dev/null || true
        sed -i '/^\s*secret[[:space:]]*=/d' "${file}" 2>/dev/null || true

        # Apply general pattern sanitization
        sanitize_file "${file}"
        sanitize_private_key_blocks "${file}"
    done
}

# ---------------------------------------------------------------------------
# Sanitize: Docker configs — remove registry credentials
# ---------------------------------------------------------------------------
sanitize_docker_configs() {
    local docker_dir="${BACKUP_DIR}/docker"
    [ -d "${docker_dir}" ] || return

    info "Sanitizing Docker configuration..."

    # daemon.json might have registry passwords
    if [ -f "${docker_dir}/daemon.json" ]; then
        sanitize_file "${docker_dir}/daemon.json"
    fi

    # Remove any accidentally captured docker config.json with auth tokens
    find "${docker_dir}" -name "config.json" | while IFS= read -r file; do
        if grep -q '"auths"' "${file}" 2>/dev/null; then
            warn "Removing Docker auth config: ${file}"
            rm -f "${file}"
        fi
    done
}

# ---------------------------------------------------------------------------
# Sanitize: Network configs — remove PSKs and passwords from NM connections
# ---------------------------------------------------------------------------
sanitize_network_configs() {
    local net_dir="${BACKUP_DIR}/network"
    [ -d "${net_dir}" ] || return

    info "Sanitizing network configuration files..."

    # NetworkManager connections may have wifi PSKs
    find "${net_dir}" -name "*.nmconnection.bak" | while IFS= read -r file; do
        sed -i '/^psk=/d' "${file}" 2>/dev/null || true
        sed -i '/^password=/d' "${file}" 2>/dev/null || true
        sed -i '/^passwd-flags=/d' "${file}" 2>/dev/null || true
        sanitize_file "${file}"
    done

    # Netplan files may have wifi passwords
    find "${net_dir}" -name "*.yaml" | while IFS= read -r file; do
        sed -i '/\bpassword:/d' "${file}" 2>/dev/null || true
        sanitize_file "${file}"
    done
}

# ---------------------------------------------------------------------------
# Run all sanitization on general file tree
# ---------------------------------------------------------------------------
sanitize_all_files() {
    info "Running pattern-based sanitization across all backup files..."

    find "${BACKUP_DIR}" -type f | while IFS= read -r file; do
        sanitize_file "${file}"
        sanitize_private_key_blocks "${file}"
    done
}

# ---------------------------------------------------------------------------
# Write sanitization report
# ---------------------------------------------------------------------------
write_report() {
    local report="${BACKUP_DIR}/sanitize-report.json"
    cat > "${report}" <<EOF
{
  "node": "${NODE_NAME}",
  "timestamp": "${TIMESTAMP}",
  "total_redactions": ${REDACTION_COUNT},
  "patterns_applied": ${#PATTERNS[@]},
  "ips_redacted": "${LAB_REDACT_IPS:-0}",
  "status": "complete"
}
EOF
    info "Sanitization report written: ${report}"
    info "Total redactions applied: ${REDACTION_COUNT}"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    info "=== Sanitization Starting: ${NODE_NAME} ==="

    if [ ! -d "${BACKUP_DIR}" ]; then
        error "Backup directory not found: ${BACKUP_DIR}"
        error "Run lab-backup.sh first."
        exit 1
    fi

    remove_excluded_files
    sanitize_proxmox_configs
    sanitize_docker_configs
    sanitize_network_configs
    sanitize_ips
    sanitize_all_files
    write_report

    info "=== Sanitization Complete: ${REDACTION_COUNT} redaction(s) applied ==="
}

main "$@"
