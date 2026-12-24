# media-stack

Self-hosted Docker Compose media automation stack for Raspberry Pi 5 (ARM64):
**Jellyfin** (for Direct Play with Infuse on Apple TV) + **Sonarr**, **Radarr**, **Bazarr**, **Prowlarr**, **qBittorrent** behind **Gluetun (Surfshark WireGuard)**, and **Watchtower**.

## Services & Web UIs

| Service | Purpose | URL |
|---|---|---|
| **Homepage** | Dashboard with quick links, live *arr stats, VPN IP & disk usage | `http://rpi.local:3000` |
| **Jellyfin** | Media server (pair with Infuse in Direct Mode) | `http://rpi.local:8096` |
| **qBittorrent** | Torrent client (routed through Surfshark VPN) | `http://rpi.local:8081` |
| **Prowlarr** | Indexer manager | `http://rpi.local:9696` |
| **Sonarr** | TV show automation | `http://rpi.local:8989` |
| **Radarr** | Movie automation | `http://rpi.local:7878` |
| **Bazarr** | Subtitle automation | `http://rpi.local:6767` |

## Quick Start

1. Ensure external storage is mounted at `/mnt/storage` (via `~/rpi-infra/scripts/setup_storage.sh`).
2. Copy `.env.example` to `.env` and fill in your **Surfshark WireGuard** credentials:
   - In the Surfshark web portal: **VPN → Manual setup → Router → WireGuard → I don't have a keypair → Generate → Download any `.conf`**
   - Open the `.conf` and copy from `[Interface]`:
     - `PrivateKey` → `WIREGUARD_PRIVATE_KEY`
     - IPv4 CIDR from `Address` (e.g. `10.14.0.2/16`) → `WIREGUARD_ADDRESSES`
3. Start the stack and auto-wire all services:
   ```bash
   cd ~/media-stack
   docker compose up -d
   ./scripts/configure.sh
   ```
4. Verify qBittorrent is using Surfshark's IP (not your home IP):
   ```bash
   docker exec qbittorrent curl -s https://ipinfo.io/json
   ```
5. Get qBittorrent's initial temporary password (to change it in the WebUI):
   ```bash
   docker logs qbittorrent | grep -i password
   ```

## Remaining Manual Steps (Clean-Slate Setup Only)

`scripts/configure.sh` automatically wires qBittorrent (save path, Docker-subnet bypass, 1.0 ratio / 12h seeding limit), Sonarr & Radarr (root folders + qBittorrent client), Prowlarr (Sonarr/Radarr sync + Gluetun VPN proxy), Bazarr (Sonarr/Radarr + English profile + 5 free providers), and Homepage (live *arr, VPN, and qBittorrent widgets).

On a brand-new setup without a backup, you only need to set your personal logins and pick indexers/libraries:

1. **qBittorrent (`:8081`):** Change the temporary `admin` password in **Tools → Options → Web UI**.
2. **Sonarr (`:8989`), Radarr (`:7878`), Prowlarr (`:9696`):** Create your Forms login; in Prowlarr, add your preferred indexers (tag `vpn` on any you want routed through `gluetun:8888`).
3. **Jellyfin (`:8096`) & Infuse (Apple TV):** Complete the wizard, add `/data/movies` and `/data/tv` libraries, create an API key (**Dashboard → API Keys**), and optionally re-run `JELLYFIN_API_KEY=<key> ./scripts/configure.sh` to wire Jellyfin Connect in Sonarr & Radarr. In Infuse, connect to `http://rpi.local:8096` (**Direct Mode**).

## Backups & Zero-Click Restore on a Fresh Pi

Your configured logins, API keys, indexers, root folders, Jellyfin libraries, watched history, and `.env` are backed up to `/mnt/storage/backups/media-stack/` (keeping the last 2 snapshots; weekly timer runs Sundays at 03:30).

- **Manual backup anytime:**
  ```bash
  ~/media-stack/scripts/backup.sh
  ```
- **Enable weekly backup timer:**
  ```bash
  ~/media-stack/scripts/install_backup_timer.sh
  ```
- **Restore on a freshly flashed / new Pi** (after `rpi-infra`'s `bootstrap.sh` + `setup_storage.sh`):
  ```bash
  ~/media-stack/scripts/restore.sh
  ~/media-stack/scripts/install_backup_timer.sh
  ```
