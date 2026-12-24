#!/usr/bin/env bash
# Creates a consistent tar.gz backup of media-stack config/ and .env on /mnt/storage.
# Briefly stops app containers (~3s) during archiving to keep SQLite DBs clean,
# and always restarts them via EXIT trap.
set -euo pipefail

STACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STORAGE_MOUNT="${STORAGE_MOUNT:-/mnt/storage}"
BACKUP_DIR="${BACKUP_DIR:-${STORAGE_MOUNT}/backups/media-stack}"
KEEP_BACKUPS="${KEEP_BACKUPS:-2}"

APP_SERVICES=(sonarr radarr prowlarr bazarr jellyfin qbittorrent)

if ! mountpoint -q "${STORAGE_MOUNT}"; then
  echo "ERROR: ${STORAGE_MOUNT} is not mounted. Refusing to write backups to SD card." >&2
  exit 1
fi

if [[ ! -f "${STACK_DIR}/.env" || ! -d "${STACK_DIR}/config" ]]; then
  echo "ERROR: Missing .env or config/ in ${STACK_DIR}." >&2
  exit 1
fi

if docker info >/dev/null 2>&1; then
  DOCKER=(docker)
else
  DOCKER=(sudo docker)
fi

mkdir -p "${BACKUP_DIR}"
chmod 700 "${BACKUP_DIR}"

TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
ARCHIVE="${BACKUP_DIR}/media-stack-${TIMESTAMP}.tar.gz"

stopped=0
restart_apps() {
  if [[ "${stopped}" == "1" ]]; then
    echo "=== Starting app containers ==="
    "${DOCKER[@]}" compose -f "${STACK_DIR}/docker-compose.yml" start "${APP_SERVICES[@]}" >/dev/null
    stopped=0
  fi
}
trap restart_apps EXIT

echo "=== Stopping app containers briefly for consistent SQLite backup ==="
"${DOCKER[@]}" compose -f "${STACK_DIR}/docker-compose.yml" stop "${APP_SERVICES[@]}" >/dev/null
stopped=1

echo "=== Archiving .env and config/ -> ${ARCHIVE} ==="
(
  umask 077
  tar -C "${STACK_DIR}" -czf "${ARCHIVE}" \
    --exclude='config/gluetun' \
    --exclude='config/jellyfin/cache' \
    --exclude='config/jellyfin/transcodes' \
    --exclude='config/jellyfin/log' \
    --exclude='config/homepage/logs' \
    --exclude='config/*/logs' \
    --exclude='config/*/Backups' \
    .env config
)

restart_apps

echo "=== Verifying archive integrity ==="
tar -tzf "${ARCHIVE}" >/dev/null
chmod 600 "${ARCHIVE}"

# Prune older backups, keeping the newest KEEP_BACKUPS archives
mapfile -t archives < <(ls -1t "${BACKUP_DIR}"/media-stack-*.tar.gz 2>/dev/null || true)
if (( ${#archives[@]} > KEEP_BACKUPS )); then
  for old in "${archives[@]:KEEP_BACKUPS}"; do
    echo "=== Pruning old backup: $(basename "${old}") ==="
    rm -f "${old}"
  done
fi

echo "=== Backup complete ==="
ls -lh "${BACKUP_DIR}"/media-stack-*.tar.gz
