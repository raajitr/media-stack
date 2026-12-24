# AGENTS.md — media-stack

Instructions for AI coding agents working with this self-hosted Raspberry Pi 5 media automation stack.

## Scope & Architecture

- This repo owns the **Docker Compose media stack and backup/restore automation** only.
- Shared host OS setup, Docker installation, external USB storage mounting (`/mnt/storage`), Samba sharing, and Tailscale Funnel live in the separate **`rpi-infra`** repository.
- **Target Host:** Raspberry Pi 5 (`aarch64` / ARM64, 4 GB RAM), Debian 13 (Trixie), Docker Engine 29+ with Compose plugin.
- **Playback model:** Direct Play via **Jellyfin + Infuse (Apple TV)** — no heavy transcoding needed.

## Services & Ports

| Container | Image | Host Port(s) | Network |
|---|---|---|---|
| `homepage` | `ghcr.io/gethomepage/homepage:latest` | `3000` | `media` |
| `jellyfin` | `lscr.io/linuxserver/jellyfin:latest` | `8096`, `7359/udp` | `media` |
| `gluetun` | `qmcgaw/gluetun:latest` | `8081`, `6881/tcp`, `6881/udp` | `media` |
| `qbittorrent` | `lscr.io/linuxserver/qbittorrent:latest` | *(via `gluetun`)* | `service:gluetun` |
| `prowlarr` | `lscr.io/linuxserver/prowlarr:latest` | `9696` | `media` |
| `sonarr` | `lscr.io/linuxserver/sonarr:latest` | `8989` | `media` |
| `radarr` | `lscr.io/linuxserver/radarr:latest` | `7878` | `media` |
| `bazarr` | `lscr.io/linuxserver/bazarr:latest` | `6767` | `media` |
| `watchtower` | `nickfedor/watchtower:latest` | *(none)* | `media` |

## Rules & Conventions

1. **Never commit secrets, API keys, or live configs.**
   - `.env` (Surfshark WireGuard private key & addresses) and `config/` (all app SQLite DBs, credentials, `*arr` API keys, `config/homepage/services.yaml`) are `.gitignore`d and must never be committed.
   - Keep `.env` and `config/homepage/services.yaml` at `chmod 600`.
2. **Do not bind host port `8080`.**
   - Keep qBittorrent on `8081` rather than `8080` so `8080` stays free for other host services (both host port and `WEBUI_PORT=8081` must match for qBittorrent CSRF checks).
3. **Preserve the single-root `/data` volume layout (TRaSH Guides hardlinks).**
   - `qbittorrent` mounts `${MEDIA_DIR}/torrents:/data/torrents`; `sonarr`, `radarr`, and `bazarr` mount `${MEDIA_DIR}:/data`.
   - Do **not** split downloads and library into separate Docker volumes (e.g. `/downloads` + `/movies`), as that breaks atomic moves and hardlinks and doubles disk usage.
4. **VPN & Watchtower safety invariants:**
   - `qbittorrent` MUST stay on `network_mode: "service:gluetun"` with `depends_on: gluetun (condition: service_healthy)`.
   - Keep `com.centurylinklabs.watchtower.enable=false` on `gluetun` so unattended updates never detach `qbittorrent`'s shared network namespace. Update `gluetun` manually (`docker compose pull gluetun && docker compose up -d gluetun qbittorrent`).
   - Use **`nickfedor/watchtower`** (NOT archived `containrrr/watchtower`, which fails on Docker Engine 29+ minimum API version).
   - Keep Gluetun's internal HTTP proxy (`8888`) and control server (`8000`) **unpublished** on the host — they are internal to the `media` Docker network only.
5. **Storage, provisioning, & backup invariants:**
   - `scripts/configure.sh` must remain **idempotent and non-destructive** (safe to re-run on an already-configured stack without duplicating clients/apps/profiles or overwriting user customizations).
   - Live app configs stay on the microSD card (`./config`) for fast SQLite I/O and HDD spin-down; consistent compressed backups live on `/mnt/storage/backups/media-stack/` (weekly Sunday 03:30 via `media-stack-backup.timer`, keeping 2 rolling snapshots).
   - `scripts/backup.sh` must refuse to run if `/mnt/storage` is not mounted and must always restart stopped app containers via an `EXIT` trap.
   - `scripts/restore.sh` must refuse to overwrite a non-empty `config/` directory unless `--force` is passed.
6. **Manual & interactive runbooks:** Refer to `SKILLS.md` for Surfshark key generation, UI wiring, VPN verification, and fresh-Pi disaster recovery.
