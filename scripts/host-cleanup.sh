#!/usr/bin/env bash
# ==============================================================================
# SERVER-SENTRY: Host cache & orphan cleanup (called by janitor.sh)
# ==============================================================================
# Cleans what builds up on the host outside Docker images:
#   1. npm download cache (~/.npm/_cacache) and old npx packages (~/.npm/_npx)
#   2. pip cache (~/.cache/pip)
#   3. Old temp files in /tmp (Claude scratch dirs, Remotion bundles)
#   4. Remote IDE servers (VS Code, Antigravity, Cursor, Windsurf):
#      - whole server dir when nobody used it for IDE_STALE_DAYS
#      - old server versions inside a server dir still in use (keeps the newest 2)
#   5. Dangling Docker volumes (no container uses them):
#      - first night seen: only recorded
#      - after VOLUME_GRACE_DAYS still dangling: backed up to tar.gz, then removed
#      - backups older than VOLUME_BACKUP_KEEP_DAYS are deleted
#
# Nothing in use is touched: every path is checked against running processes.
#
# Usage: host-cleanup.sh [--dry-run] [--summary-file FILE]
#   --dry-run        only print what would be removed
#   --summary-file   append one line per cleaned item (for the Telegram report)
# ==============================================================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -f "${PROJECT_DIR}/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${PROJECT_DIR}/.env"
  set +a
fi

DRY_RUN=0
SUMMARY_FILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --summary-file) SUMMARY_FILE="$2"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

HOME_DIR="${CLEANUP_HOME:-/home/ubuntu}"
TMP_MAX_AGE_DAYS="${CLEANUP_TMP_DAYS:-7}"
NPX_MAX_AGE_DAYS="${CLEANUP_NPX_DAYS:-14}"
IDE_STALE_DAYS="${CLEANUP_IDE_STALE_DAYS:-21}"
IDE_KEEP_VERSIONS="${CLEANUP_IDE_KEEP_VERSIONS:-2}"
VOLUME_GRACE_DAYS="${CLEANUP_VOLUME_GRACE_DAYS:-14}"
VOLUME_BACKUP_KEEP_DAYS="${CLEANUP_VOLUME_BACKUP_KEEP_DAYS:-30}"
VOLUME_BACKUP_DIR="${CLEANUP_VOLUME_BACKUP_DIR:-${HOME_DIR}/backups/server-sentry/volumes}"
STATE_DIR="${PROJECT_DIR}/state"
VOLUME_STATE="${STATE_DIR}/dangling-volumes.tsv"

SUDO=""
if [[ $(id -u) -ne 0 ]] && sudo -n true 2>/dev/null; then
  SUDO="sudo -n"
fi

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------
log() { echo "  $*"; }

summary() {
  [[ -n "${SUMMARY_FILE}" ]] && echo "$*" >> "${SUMMARY_FILE}"
  return 0
}

size_of() {
  ${SUDO} du -sh "$@" 2>/dev/null | awk '{print $1}' | tail -1
}

# Paths used right now by any process (cwd, executable or command line).
# Built once, then searched with grep.
IN_USE_FILE="$(mktemp)"
trap 'rm -f "${IN_USE_FILE}"' EXIT
for p in /proc/[0-9]*; do
  {
    ${SUDO} readlink "${p}/cwd" 2>/dev/null
    ${SUDO} readlink "${p}/exe" 2>/dev/null
    ${SUDO} cat "${p}/cmdline" 2>/dev/null | tr '\0' '\n'
  } >> "${IN_USE_FILE}"
done

in_use() {
  grep -qF -- "$1" "${IN_USE_FILE}"
}

# True when nothing under $1 (3 levels deep) changed in the last $2 days.
untouched_for() {
  local dir="$1" days="$2"
  [[ -z "$(find "${dir}" -maxdepth 3 -newermt "${days} days ago" -print -quit 2>/dev/null)" ]]
}

# True when no file under $1 (4 levels deep) was read in the last $2 days.
# Uses access time (the disk is mounted with relatime, updated once a day).
unread_for() {
  local dir="$1" days="$2"
  [[ -z "$(find "${dir}" -maxdepth 4 -type f -newerat "${days} days ago" -print -quit 2>/dev/null)" ]]
}

# Per-section totals for the Telegram report
SECTION_COUNT=0
SECTION_KB=0
SECTION_DISK_BEFORE=0
disk_used_kb() { df -k / | awk 'NR==2 {print $3}'; }
section_start() { SECTION_COUNT=0; SECTION_KB=0; SECTION_DISK_BEFORE="$(disk_used_kb)"; }
section_end() {
  local label="$1" human freed
  (( SECTION_COUNT > 0 )) || return 0
  # Real run: measure what the disk actually got back (per-path du overcounts
  # hard-linked files). Dry run: sum of du, an upper bound.
  if [[ ${DRY_RUN} -eq 0 ]]; then
    freed=$((SECTION_DISK_BEFORE - $(disk_used_kb)))
    (( freed > 0 )) && SECTION_KB="${freed}" || SECTION_KB=0
  fi
  human="$(awk -v kb="${SECTION_KB}" 'BEGIN { if (kb >= 1048576) printf "%.1f GB", kb/1048576; else if (kb >= 1024) printf "%.0f MB", kb/1024; else printf "%d KB", kb }')"
  summary "${label}: ${human} (${SECTION_COUNT} item(s))"
}

remove_path() {
  local path="$1" why="$2" kb
  [[ -e "${path}" ]] || return 0
  if in_use "${path}"; then
    log "skip (in use): ${path}"
    return 0
  fi
  kb="$(${SUDO} du -sk "${path}" 2>/dev/null | awk '{print $1}' | tail -1)"
  kb="${kb:-0}"
  if [[ ${DRY_RUN} -eq 1 ]]; then
    log "[dry-run] would remove ${path} (${kb} KB) - ${why}"
  else
    rm -rf -- "${path}" 2>/dev/null || ${SUDO} rm -rf -- "${path}"
    log "removed ${path} (${kb} KB) - ${why}"
  fi
  SECTION_COUNT=$((SECTION_COUNT + 1))
  SECTION_KB=$((SECTION_KB + kb))
}

# ------------------------------------------------------------------------------
# 1. npm
# ------------------------------------------------------------------------------
echo "[host 1/5] npm cache..."
section_start
remove_path "${HOME_DIR}/.npm/_cacache" "npm download cache"
if [[ -d "${HOME_DIR}/.npm/_npx" ]]; then
  while IFS= read -r dir; do
    remove_path "${dir}" "npx package unused for ${NPX_MAX_AGE_DAYS}+ days"
  done < <(find "${HOME_DIR}/.npm/_npx" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | while read -r d; do unread_for "$d" "${NPX_MAX_AGE_DAYS}" && echo "$d"; done)
fi
section_end "npm cache"

# ------------------------------------------------------------------------------
# 2. pip
# ------------------------------------------------------------------------------
echo "[host 2/5] pip cache..."
section_start
remove_path "${HOME_DIR}/.cache/pip" "pip download cache"
section_end "pip cache"

# ------------------------------------------------------------------------------
# 3. /tmp
# ------------------------------------------------------------------------------
echo "[host 3/5] old temp files..."
section_start
while IFS= read -r path; do
  remove_path "${path}" "temp older than ${TMP_MAX_AGE_DAYS} days"
done < <(
  {
    # Claude Code scratch dirs: /tmp/claude-<uid>/<-project-path>/<session>
    find /tmp -mindepth 2 -maxdepth 2 -type d -path '/tmp/claude-*/-*' 2>/dev/null | while read -r d; do
      find "$d" -mindepth 1 -maxdepth 1 -type d 2>/dev/null
    done
    find /tmp -maxdepth 1 -type d -name 'remotion-webpack-bundle-*' 2>/dev/null
  } | while read -r d; do untouched_for "$d" "${TMP_MAX_AGE_DAYS}" && echo "$d"; done
)
section_end "old temp files"

# ------------------------------------------------------------------------------
# 4. Remote IDE servers
# ------------------------------------------------------------------------------
echo "[host 4/5] remote IDE servers..."
section_start

# Removes all but the newest $keep entries matching $pattern in $dir,
# when they are untouched for 7+ days and not in use.
prune_versions() {
  local dir="$1" pattern="$2" keep="$3" label="$4"
  [[ -d "${dir}" ]] || return 0
  local old
  # Process substitution (not a pipe) so remove_path updates the section totals
  while read -r old; do
    untouched_for "${old}" 7 && remove_path "${old}" "old ${label} version"
  done < <(find "${dir}" -mindepth 1 -maxdepth 1 -name "${pattern}" -printf '%T@ %p\n' 2>/dev/null \
             | sort -rn | awk '{print $2}' | tail -n +"$((keep + 1))")
  return 0
}

for ide in .vscode-server .antigravity-ide-server .antigravity-server .cursor-server .windsurf-server; do
  dir="${HOME_DIR}/${ide}"
  [[ -d "${dir}" ]] || continue
  if untouched_for "${dir}" "${IDE_STALE_DAYS}" && ! in_use "${dir}"; then
    remove_path "${dir}" "IDE server unused for ${IDE_STALE_DAYS}+ days"
    continue
  fi
  prune_versions "${dir}/cli/servers" 'Stable-*' "${IDE_KEEP_VERSIONS}" "${ide}"
  prune_versions "${dir}" 'code-*' "${IDE_KEEP_VERSIONS}" "${ide} CLI"
  prune_versions "${dir}/bin" '*' "${IDE_KEEP_VERSIONS}" "${ide}"
done
section_end "remote IDE servers"

# ------------------------------------------------------------------------------
# 5. Dangling Docker volumes (grace period + backup before removal)
# ------------------------------------------------------------------------------
echo "[host 5/5] dangling Docker volumes..."
section_start
if command -v docker &>/dev/null; then
  if [[ ${DRY_RUN} -eq 0 ]]; then
    mkdir -p "${STATE_DIR}"
    touch "${VOLUME_STATE}"
  fi
  now="$(date +%s)"
  grace_secs=$((VOLUME_GRACE_DAYS * 86400))
  new_state="$(mktemp)"

  while IFS= read -r vol; do
    [[ -n "${vol}" ]] || continue
    first_seen="$(awk -F'\t' -v v="${vol}" '$1 == v {print $2}' "${VOLUME_STATE}" 2>/dev/null)"
    [[ -n "${first_seen}" ]] || first_seen="${now}"
    age_days=$(( (now - first_seen) / 86400 ))

    if (( now - first_seen < grace_secs )); then
      log "dangling volume ${vol}: waiting (${age_days}/${VOLUME_GRACE_DAYS} days)"
      printf '%s\t%s\n' "${vol}" "${first_seen}" >> "${new_state}"
      continue
    fi

    mountpoint="$(docker volume inspect --format '{{.Mountpoint}}' "${vol}" 2>/dev/null)"
    size="$(size_of "${mountpoint}")"
    backup="${VOLUME_BACKUP_DIR}/${vol}-$(date +%F).tar.gz"
    if [[ ${DRY_RUN} -eq 1 ]]; then
      log "[dry-run] would back up and remove volume ${vol} (${size}) -> ${backup}"
      printf '%s\t%s\n' "${vol}" "${first_seen}" >> "${new_state}"
    else
      mkdir -p "${VOLUME_BACKUP_DIR}"
      if ${SUDO} tar -czf "${backup}" -C "${mountpoint}" . 2>/dev/null; then
        ${SUDO} chown "$(id -u):$(id -g)" "${backup}" 2>/dev/null || true
        if docker volume rm "${vol}" >/dev/null 2>&1; then
          log "removed volume ${vol} (${size}), backup: ${backup}"
        else
          log "could not remove volume ${vol}, keeping it"
          printf '%s\t%s\n' "${vol}" "${first_seen}" >> "${new_state}"
          continue
        fi
      else
        log "backup failed for volume ${vol}, keeping it"
        printf '%s\t%s\n' "${vol}" "${first_seen}" >> "${new_state}"
        continue
      fi
    fi
    summary "volume ${vol} $([[ ${DRY_RUN} -eq 1 ]] && echo "would be removed" || echo removed) (${size}, dangling ${age_days}+ days, backup kept ${VOLUME_BACKUP_KEEP_DAYS} days)"
  done < <(docker volume ls -q --filter dangling=true 2>/dev/null)

  if [[ ${DRY_RUN} -eq 0 ]]; then
    mv "${new_state}" "${VOLUME_STATE}"
    find "${VOLUME_BACKUP_DIR}" -maxdepth 1 -name '*.tar.gz' -mtime +"${VOLUME_BACKUP_KEEP_DAYS}" -delete 2>/dev/null || true
  else
    rm -f "${new_state}"
  fi
  waiting="$(docker volume ls -q --filter dangling=true 2>/dev/null | wc -l | tr -d ' ')"
  (( waiting > 0 )) && summary "dangling volumes waiting for the ${VOLUME_GRACE_DAYS}-day grace period: ${waiting}"
fi

exit 0
