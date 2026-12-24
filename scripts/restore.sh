#!/usr/bin/env bash
# Restores media-stack .env and config/ from a backup on /mnt/storage and starts the stack.
# Usage: ./scripts/restore.sh [--force] [path/to/backup.tar.gz]
set -euo pipefail

STACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STORAGE_MOUNT="${STORAGE_MOUNT:-/mnt/storage}"
BACKUP_DIR="${BACKUP_DIR:-${STORAGE_MOUNT}/backups/media-stack}"

FORCE=0
ARCHIVE=""
for arg in "$@"; do
  case "${arg}" in
    --force) FORCE=1 ;;
    *) ARCHIVE="${arg}" ;;
  esac
done

if ! mountpoint -q "${STORAGE_MOUNT}"; then
  echo "ERROR: ${STORAGE_MOUNT} is not mounted. Run ~/rpi-infra/scripts/setup_storage.sh first." >&2
  exit 1
fi

if [[ -z "${ARCHIVE}" ]]; then
  ARCHIVE="$(ls -1t "${BACKUP_DIR}"/media-stack-*.tar.gz 2>/dev/null | head -n 1 || true)"
fi

if [[ -z "${ARCHIVE}" || ! -f "${ARCHIVE}" ]]; then
  echo "ERROR: No backup archive found in ${BACKUP_DIR}." >&2
  exit 1
fi

if [[ "${FORCE}" != "1" && -d "${STACK_DIR}/config" && -n "$(ls -A "${STACK_DIR}/config" 2>/dev/null)" ]]; then
  echo "ERROR: ${STACK_DIR}/config already exists and is not empty." >&2
  echo "Pass --force to overwrite the existing config: $0 --force" >&2
  exit 1
fi

if docker info >/dev/null 2>&1; then
  DOCKER=(docker)
else
  DOCKER=(sudo docker)
fi

echo "=== Stopping any running media-stack containers ==="
"${DOCKER[@]}" compose -f "${STACK_DIR}/docker-compose.yml" down 2>/dev/null || true

echo "=== Restoring from ${ARCHIVE} ==="
tar -C "${STACK_DIR}" -xzf "${ARCHIVE}"
chmod 600 "${STACK_DIR}/.env"

echo "=== Starting media-stack ==="
"${DOCKER[@]}" compose -f "${STACK_DIR}/docker-compose.yml" up -d

echo "=== Restore complete ==="
"${DOCKER[@]}" compose -f "${STACK_DIR}/docker-compose.yml" ps
