#!/usr/bin/env bash
# =============================================================================
# lab-git-push.sh — GitOps Commit and Push
# =============================================================================
# Copies sanitized node state from the staging directory into the git
# repository, commits it, and pushes to the remote. Must run AFTER
# lab-sanitize.sh has processed the staging directory.
#
# Usage:
#   ./lab-git-push.sh [NODE_NAME] [STAGING_DIR] [REPO_DIR]
#   NODE_NAME  defaults to $(hostname -s)
#   STAGING_DIR defaults to /tmp/lab-backup-staging
#   REPO_DIR   defaults to the directory containing this script's parent
#
# Author: Micheal Breedlove
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NODE_NAME="${1:-$(hostname -s)}"
STAGING_DIR="${2:-/tmp/lab-backup-staging}"
REPO_DIR="${3:-$(dirname "${SCRIPT_DIR}")}"
TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
PUSH_LOG="${STAGING_DIR}/push.log"

BACKUP_SRC="${STAGING_DIR}/${NODE_NAME}"
REPO_NODES_DIR="${REPO_DIR}/nodes/${NODE_NAME}"

# Git identity (CI/cron context)
GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-lab-backup-bot}"
GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-lab-backup@homelab.local}"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
log() { echo "[${TIMESTAMP}] [$1] ${*:2}" | tee -a "${PUSH_LOG}"; }
info()  { log "INFO " "$@"; }
warn()  { log "WARN " "$@"; }
error() { log "ERROR" "$@"; }

# ---------------------------------------------------------------------------
# Preflight checks
# ---------------------------------------------------------------------------
preflight() {
    info "Running preflight checks..."

    # Staging dir must exist
    if [ ! -d "${BACKUP_SRC}" ]; then
        error "Staging directory not found: ${BACKUP_SRC}"
        error "Run lab-backup.sh then lab-sanitize.sh first."
        exit 1
    fi

    # Sanitize report must be present (proves sanitization ran)
    if [ ! -f "${BACKUP_SRC}/sanitize-report.json" ]; then
        error "Sanitize report not found in ${BACKUP_SRC}."
        error "Run lab-sanitize.sh before committing."
        exit 1
    fi

    # Repo directory must be a git repo
    if ! git -C "${REPO_DIR}" rev-parse --git-dir &>/dev/null; then
        error "Not a git repository: ${REPO_DIR}"
        exit 1
    fi

    # Must have a remote configured
    if ! git -C "${REPO_DIR}" remote get-url origin &>/dev/null; then
        error "No 'origin' remote configured in ${REPO_DIR}"
        exit 1
    fi

    # Verify no outstanding merge conflicts
    if git -C "${REPO_DIR}" status --porcelain | grep -q "^UU"; then
        error "Unresolved merge conflicts in repo. Resolve before running backup push."
        exit 1
    fi

    info "Preflight checks passed."
}

# ---------------------------------------------------------------------------
# Sync staging data into repo nodes directory
# ---------------------------------------------------------------------------
sync_to_repo() {
    info "Syncing ${NODE_NAME} state to repo..."

    mkdir -p "${REPO_NODES_DIR}"

    # rsync preserves structure; --delete removes stale files
    rsync -av --delete \
        --exclude=".git" \
        "${BACKUP_SRC}/" \
        "${REPO_NODES_DIR}/" 2>&1 | tee -a "${PUSH_LOG}" || {
            # Fallback if rsync not available
            warn "rsync not found, falling back to cp"
            rm -rf "${REPO_NODES_DIR}"
            cp -r "${BACKUP_SRC}" "${REPO_NODES_DIR}"
        }

    # Write a node index file for quick reference
    cat > "${REPO_NODES_DIR}/README.md" <<EOF
# Node: ${NODE_NAME}

Last backup: \`${TIMESTAMP}\`

This directory contains the sanitized operational state of the **${NODE_NAME}** node,
automatically committed by the GitOps backup pipeline.

## Contents

| Path | Description |
|------|-------------|
| \`metadata.json\` | Node identity, OS, kernel, backup timestamp |
| \`services/\` | Systemd unit state (enabled, active, failed, timers) |
| \`docker/\` | Container, image, volume, and network inventory |
| \`network/\` | Interface config, routes, firewall rules |
| \`packages/\` | Installed package manifest |
| \`crontabs/\` | Scheduled tasks |
| \`proxmox/\` | PVE VM/LXC configs and cluster state (if applicable) |
| \`configs/\` | Key system configuration files |
| \`system-info.txt\` | CPU, memory, disk, PCI hardware inventory |
| \`sanitize-report.json\` | Redaction count and patterns applied |

> **Note:** All credential-bearing fields have been redacted by \`lab-sanitize.sh\`
> prior to this commit. See \`sanitize-report.json\` for details.
EOF

    info "Sync complete."
}

# ---------------------------------------------------------------------------
# Git commit
# ---------------------------------------------------------------------------
git_commit() {
    info "Staging changes for commit..."

    cd "${REPO_DIR}"

    # Configure git identity if not already set
    git config user.name  "${GIT_AUTHOR_NAME}"  2>/dev/null || true
    git config user.email "${GIT_AUTHOR_EMAIL}" 2>/dev/null || true

    # Stage only the node's directory (never stage root-level sensitive files)
    git add "nodes/${NODE_NAME}/"

    # Check if there are actually staged changes
    if git diff --cached --quiet; then
        info "No changes detected for ${NODE_NAME} — state unchanged since last backup."
        return 0
    fi

    # Build commit message with stats
    local changed_files
    changed_files=$(git diff --cached --name-only | wc -l | tr -d ' ')

    local commit_msg
    commit_msg="backup(${NODE_NAME}): automated state snapshot ${TIMESTAMP}

Node: ${NODE_NAME}
Timestamp: ${TIMESTAMP}
Files changed: ${changed_files}
Sanitization: $(grep -o '"total_redactions": [0-9]*' "${BACKUP_SRC}/sanitize-report.json" 2>/dev/null || echo 'N/A') redactions applied

[skip ci]"
    # Note: [skip ci] prevents CI from re-scanning the backup commit itself,
    # as the sanitizer has already cleaned it. Remove this if you want CI
    # to re-verify every backup commit (adds CI minutes but increases assurance).

    git commit -m "${commit_msg}"
    info "Committed: ${changed_files} file(s) changed."
}

# ---------------------------------------------------------------------------
# Git push with retry
# ---------------------------------------------------------------------------
git_push() {
    info "Pushing to remote origin..."

    cd "${REPO_DIR}"

    local max_retries=3
    local attempt=1

    while [ "${attempt}" -le "${max_retries}" ]; do
        info "Push attempt ${attempt}/${max_retries}..."

        # Pull --rebase to handle concurrent pushes from multiple nodes
        if git pull --rebase origin "$(git branch --show-current)" 2>&1 | tee -a "${PUSH_LOG}"; then
            if git push origin "$(git branch --show-current)" 2>&1 | tee -a "${PUSH_LOG}"; then
                info "Push successful on attempt ${attempt}."
                return 0
            fi
        fi

        warn "Push attempt ${attempt} failed. Waiting before retry..."
        sleep $(( attempt * 15 ))
        attempt=$(( attempt + 1 ))
    done

    error "All ${max_retries} push attempts failed."
    exit 1
}

# ---------------------------------------------------------------------------
# Cleanup staging directory
# ---------------------------------------------------------------------------
cleanup_staging() {
    if [ "${LAB_KEEP_STAGING:-0}" == "1" ]; then
        info "LAB_KEEP_STAGING=1 — retaining staging directory: ${STAGING_DIR}"
        return
    fi

    info "Cleaning up staging directory..."
    rm -rf "${STAGING_DIR}"
    info "Staging directory removed."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    info "=== Git Push Starting: ${NODE_NAME} ==="

    preflight
    sync_to_repo
    git_commit
    git_push
    cleanup_staging

    info "=== Git Push Complete: ${NODE_NAME} at ${TIMESTAMP} ==="
}

main "$@"
