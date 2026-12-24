#!/usr/bin/env bash
# Installs/updates the weekly systemd timer for media-stack config backups (Sunday 03:30).
set -euo pipefail

STACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_USER="${RUN_USER:-${USER}}"

cat <<EOF | sudo tee /etc/systemd/system/media-stack-backup.service >/dev/null
[Unit]
Description=Backup media-stack config and .env to /mnt/storage
After=network-online.target docker.service mnt-storage.mount
RequiresMountsFor=/mnt/storage

[Service]
Type=oneshot
User=${RUN_USER}
Group=${RUN_USER}
SupplementaryGroups=docker
ExecStart=${STACK_DIR}/scripts/backup.sh
EOF

cat <<'EOF' | sudo tee /etc/systemd/system/media-stack-backup.timer >/dev/null
[Unit]
Description=Weekly media-stack config backup

[Timer]
OnCalendar=Sun *-*-* 03:30:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now media-stack-backup.timer
systemctl list-timers --no-pager media-stack-backup.timer
