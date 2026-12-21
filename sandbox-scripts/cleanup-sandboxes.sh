#!/usr/bin/env bash
# =============================================================================
# Web IDE — Sandbox Container & Temp Workspace Cleanup Utility
# =============================================================================
# Safely removes lingering sandbox Docker containers labeled
# `app=web-ide-sandbox` and stale `/tmp/ide-sandbox-*` directories.
# =============================================================================
set -euo pipefail

SANDBOX_LABEL="${SANDBOX_LABEL:-app=web-ide-sandbox}"
DOCKER_BIN="${DOCKER_BIN:-docker}"
TMP_ROOT="${TMPDIR:-/tmp}"
SANDBOX_TMP_ROOT="${SANDBOX_TMP_ROOT:-${HOME:-${TMP_ROOT}}/.cache/web-ide-sandbox}"
MAX_AGE_MIN="${MAX_AGE_MIN:-5}"
DRY_RUN=0
FORCE_ALL=0

usage() {
  cat <<'EOF'
Usage: cleanup-sandboxes.sh [options]

Options:
  --all             Remove all sandbox containers & temp dirs regardless of age
  --older-than <m>  Remove temp dirs older than <m> minutes (default: 5)
  --dry-run         Print what would be removed without deleting anything
  -h, --help        Show this help message
EOF
}

log_info() {
  printf '[CLEANUP] %s\n' "$*"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all|--force)
      FORCE_ALL=1
      shift
      ;;
    --older-than)
      MAX_AGE_MIN="${2:-}"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf '[CLEANUP][ERROR] Unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if ! [[ "${MAX_AGE_MIN}" =~ ^[0-9]+$ ]]; then
  printf '[CLEANUP][ERROR] --older-than must be a non-negative integer.\n' >&2
  exit 2
fi

# 1. Clean lingering Docker sandbox containers
removed_containers=0
if command -v "${DOCKER_BIN}" >/dev/null 2>&1 && "${DOCKER_BIN}" info >/dev/null 2>&1; then
  mapfile -t container_ids < <("${DOCKER_BIN}" ps -aq --filter "label=${SANDBOX_LABEL}" || true)
  if [[ "${#container_ids[@]}" -eq 0 ]]; then
    log_info "No sandbox containers found (label: ${SANDBOX_LABEL})."
  else
    for cid in "${container_ids[@]}"; do
      [[ -z "${cid}" ]] && continue
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log_info "[dry-run] Would remove container: ${cid}"
      else
        if "${DOCKER_BIN}" rm -f "${cid}" >/dev/null 2>&1; then
          log_info "Removed container: ${cid}"
          removed_containers=$((removed_containers + 1))
        fi
      fi
    done
  fi
else
  log_info "Docker daemon unavailable; skipping container cleanup."
fi

# 2. Clean stale temporary sandbox workspaces
removed_dirs=0
search_roots=("${SANDBOX_TMP_ROOT}")
if [[ "${TMP_ROOT}" != "${SANDBOX_TMP_ROOT}" ]]; then
  search_roots+=("${TMP_ROOT}")
fi

for root in "${search_roots[@]}"; do
  [[ -d "${root}" ]] || continue
  if [[ "${FORCE_ALL}" -eq 1 ]]; then
    mapfile -t stale_dirs < <(find "${root}" -maxdepth 1 -type d -name 'ide-sandbox-*' 2>/dev/null || true)
  else
    mapfile -t stale_dirs < <(find "${root}" -maxdepth 1 -type d -name 'ide-sandbox-*' -mmin "+${MAX_AGE_MIN}" 2>/dev/null || true)
  fi

  if [[ "${#stale_dirs[@]}" -eq 0 ]]; then
    log_info "No stale temp directories found in ${root}."
  else
    for dir in "${stale_dirs[@]}"; do
      [[ -z "${dir}" ]] && continue
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log_info "[dry-run] Would remove temp directory: ${dir}"
      else
        rm -rf -- "${dir}"
        log_info "Removed temp directory: ${dir}"
        removed_dirs=$((removed_dirs + 1))
      fi
    done
  fi
done

log_info "Done (containers_removed=${removed_containers}, dirs_removed=${removed_dirs})."
