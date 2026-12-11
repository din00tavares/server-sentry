#!/usr/bin/env bash
# ==============================================================================
# SERVER-SENTRY: Autonomous Maintenance & Safe Cleaner (Janitor)
# ==============================================================================
# 1. Runs safe Docker pruning (images, stopped containers, build cache).
# 2. Cleans host caches and orphans via host-cleanup.sh (npm/pip caches, old
#    temp files, unused IDE servers, dangling volumes after a grace period
#    and a backup).
# 3. Vacuums systemd journal logs to prevent disk saturation.
# 4. Measures freed disk space and container health metrics.
# 5. Dispatches a formatted report with [SERVER_NAME] to Telegram (silent at night).
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Load .env configuration
if [[ -f "${PROJECT_DIR}/.env" ]]; then
  # shellcheck disable=SC1091
  set -a
  source "${PROJECT_DIR}/.env"
  set +a
fi

PRUNE_UNTIL="${PRUNE_UNTIL_HOURS:-72h}"
DISK_ALERT_THRESHOLD="${ALERT_DISK_THRESHOLD_PERCENT:-85}"
RAM_ALERT_THRESHOLD="${ALERT_RAM_THRESHOLD_PERCENT:-90}"

# Error handler: Dispatches an emergency alert to Telegram if any unhandled error occurs
handle_error() {
  local exit_code="$?"
  local line_number="$1"
  local last_command="${BASH_COMMAND}"

  echo "=========================================================" >&2
  echo " [Server-Sentry Janitor] FATAL ERROR on line ${line_number} (exit code ${exit_code})" >&2
  echo " Failed command: ${last_command}" >&2
  echo "=========================================================" >&2

  local error_msg="🚨 <b>Janitor Maintenance FAILED!</b>

• Status: <b>Routine aborted due to an error</b>
• Failed at line: <b>${line_number}</b>
• Exit code: <b>${exit_code}</b>
• Command: <code>${last_command}</code>

⚠️ Nightly cleanup did NOT finish successfully.
Check log: <code>${PROJECT_DIR}/logs/janitor.log</code>"

  if [[ -f "${SCRIPT_DIR}/notify-telegram.sh" ]]; then
    "${SCRIPT_DIR}/notify-telegram.sh" "${error_msg}" || true
  fi

  exit "${exit_code}"
}

trap 'handle_error ${LINENO}' ERR

echo "========================================================="
echo " [Server-Sentry Janitor] Starting maintenance routine..."
echo "========================================================="

# 0. Discover new projects and sync monitors into Uptime Kuma
if [[ -f "${SCRIPT_DIR}/sync-monitors.sh" ]]; then
  echo "[0/5] Discovering new projects and synchronizing monitors..."
  "${SCRIPT_DIR}/sync-monitors.sh" || true
fi

# 1. Check and apply stable updates for Server-Sentry stack
if [[ -f "${SCRIPT_DIR}/auto-update.sh" ]]; then
  echo "[1/5] Checking and applying stable stack updates..."
  "${SCRIPT_DIR}/auto-update.sh" || true
fi

# 1. Pre-cleanup metrics
DISK_BEFORE_KB=$(df -k / | awk 'NR==2 {print $3}')
DISK_TOTAL_KB=$(df -k / | awk 'NR==2 {print $2}')

# 2. Safe Docker cleanup (stopped containers, dangling/unused images >72h, build cache)
# SAFETY NOTE: We DO NOT prune volumes (docker volume prune) to safeguard persistent DBs.
echo "[1/3] Removing stopped containers older than ${PRUNE_UNTIL}..."
docker container prune -f --filter "until=${PRUNE_UNTIL}" < /dev/null || true

echo "[2/3] Removing unused untagged images older than ${PRUNE_UNTIL}..."
docker image prune -af --filter "until=${PRUNE_UNTIL}" < /dev/null || true

echo "[3/3] Removing outdated Docker build cache..."
docker builder prune -af --filter "until=${PRUNE_UNTIL}" < /dev/null || true

# 2b. Host caches, old temp files, unused IDE servers, dangling volumes
HOST_CLEANUP_SUMMARY="$(mktemp)"
if [[ -x "${SCRIPT_DIR}/host-cleanup.sh" ]]; then
  echo "[Host] Cleaning host caches, temp files, IDE servers and dangling volumes..."
  "${SCRIPT_DIR}/host-cleanup.sh" --summary-file "${HOST_CLEANUP_SUMMARY}" < /dev/null || echo "[Host] host-cleanup.sh failed, continuing"
fi

# 3. Compact system journal logs if journalctl exists
if command -v journalctl &>/dev/null; then
  echo "[System] Vacuuming journalctl logs (retaining last 7 days / 200MB)..."
  if sudo -n true 2>/dev/null; then
    sudo journalctl --no-pager --vacuum-time=7d --vacuum-size=200M >/dev/null 2>&1 || true
  else
    journalctl --no-pager --vacuum-time=7d --vacuum-size=200M >/dev/null 2>&1 || true
  fi
fi

# 4. Post-cleanup metrics
DISK_AFTER_KB=$(df -k / | awk 'NR==2 {print $3}')
DISK_PERCENT=$(df -h / | awk 'NR==2 {print $5}' | tr -d '%')
DISK_AVAIL_HUMAN=$(df -h / | awk 'NR==2 {print $4}')
DISK_TOTAL_HUMAN=$(df -h / | awk 'NR==2 {print $2}')

# Calculate reclaimed space
if [[ ${DISK_BEFORE_KB} -ge ${DISK_AFTER_KB} ]]; then
  FREED_KB=$((DISK_BEFORE_KB - DISK_AFTER_KB))
  if [[ ${FREED_KB} -ge 1048576 ]]; then
    FREED_HUMAN="$(awk "BEGIN {printf \"%.2f GB\", ${FREED_KB}/1048576}")"
  elif [[ ${FREED_KB} -ge 1024 ]]; then
    FREED_HUMAN="$(awk "BEGIN {printf \"%.1f MB\", ${FREED_KB}/1024}")"
  else
    FREED_HUMAN="${FREED_KB} KB"
  fi
else
  FREED_HUMAN="0 MB (data stable)"
fi

# 5. Container diagnosis
TOTAL_CONTAINERS=$(docker ps -q | wc -l | tr -d ' ')
HEALTHY_CONTAINERS=$(docker ps --filter "health=healthy" -q | wc -l | tr -d ' ')
UNHEALTHY_CONTAINERS=$(docker ps --filter "health=unhealthy" -q | wc -l | tr -d ' ')

# 6. Current RAM usage
RAM_USED_PERCENT=$(free | awk '/Mem:/ {printf "%.0f", $3/$2 * 100}')

# 7. Host cleanup lines for the report
HOST_CLEANUP_LINES=""
if [[ -s "${HOST_CLEANUP_SUMMARY}" ]]; then
  while IFS= read -r line; do
    HOST_CLEANUP_LINES="${HOST_CLEANUP_LINES}
• ${line}"
  done < "${HOST_CLEANUP_SUMMARY}"
fi
rm -f "${HOST_CLEANUP_SUMMARY}"

# 8. Construct report message
STATUS_EMOJI="✅"
if [[ "${DISK_PERCENT}" -ge "${DISK_ALERT_THRESHOLD}" ]] || [[ "${UNHEALTHY_CONTAINERS}" -gt 0 ]]; then
  STATUS_EMOJI="⚠️"
fi

REPORT_MSG="<b>${STATUS_EMOJI} Daily Maintenance & Health Report</b>

🧹 <b>Cleanup Completed:</b>
• Reclaimed disk space: <b>${FREED_HUMAN}</b>
• Retention applied: images and cache > ${PRUNE_UNTIL}${HOST_CLEANUP_LINES}

📊 <b>Resource Status:</b>
• Disk: <b>${DISK_PERCENT}% used</b> (${DISK_AVAIL_HUMAN} free of ${DISK_TOTAL_HUMAN})
• RAM Memory: <b>${RAM_USED_PERCENT}% in use</b>

⚙️ <b>Docker Containers:</b>
• Total Active: <b>${TOTAL_CONTAINERS}</b>
• Healthy Containers: <b>${HEALTHY_CONTAINERS}</b>"

if [[ "${UNHEALTHY_CONTAINERS}" -gt 0 ]]; then
  REPORT_MSG="${REPORT_MSG}
• ⚠️ <b>Warning:</b> ${UNHEALTHY_CONTAINERS} container(s) reported UNHEALTHY status!"
fi

if [[ "${DISK_PERCENT}" -ge "${DISK_ALERT_THRESHOLD}" ]]; then
  REPORT_MSG="${REPORT_MSG}

🚨 <b>DISK USAGE ALERT:</b> Disk usage reached <b>${DISK_PERCENT}%</b> (threshold: ${DISK_ALERT_THRESHOLD}%)!"
fi

# 8. Dispatch notification
echo "========================================================="
echo "Report generated successfully:"
echo "${REPORT_MSG}"
echo "========================================================="

# Sends in SILENT mode (no audio, no vibration) for normal nightly maintenance.
# Triggers an audible alert only if an emergency threshold or unhealthy container is detected.
if [[ "${STATUS_EMOJI}" == "✅" ]]; then
  echo "[Server-Sentry] Sending report in SILENT mode (no audio/vibration)..."
  "${SCRIPT_DIR}/notify-telegram.sh" --silent "${REPORT_MSG}"
else
  echo "[Server-Sentry] ⚠️ Critical alert detected! Sending with standard notification sound..."
  "${SCRIPT_DIR}/notify-telegram.sh" "${REPORT_MSG}"
fi
