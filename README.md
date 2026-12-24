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
3. Start the stack:
   ```bash
   cd ~/media-stack
   docker compose up -d
   ```
4. Verify qBittorrent is using Surfshark's IP (not your home IP):
   ```bash
   docker exec qbittorrent curl -s https://ipinfo.io/json
   ```
5. Get qBittorrent's initial temporary password:
   ```bash
   docker logs qbittorrent | grep -i password
   ```

## Wiring the Apps Together (One-Time Setup)

All containers share the `media` Docker network and the same `/data` root so **hardlinks / atomic moves** work without duplicating disk space.

1. **qBittorrent (`:8081`)**
   - Change the temporary `admin` password in **Tools → Options → Web UI**.
   - Under **Downloads**, set **Default Save Path** to `/data/torrents`.
2. **Prowlarr (`:9696`)**
   - Add indexers under **Indexers**.
   - *(Optional, for ISP-blocked indexers)*: under **Settings → Indexers → Indexer Proxies**, add an **HTTP Proxy** pointing to host `gluetun`, port `8888`, give it a tag (e.g. `vpn`), and assign that tag to blocked indexers.
   - Under **Settings → Apps**, add **Sonarr** (`http://sonarr:8989`) and **Radarr** (`http://radarr:7878`) with Prowlarr Server `http://prowlarr:9696` and each app's API key (**Settings → General**).
3. **Sonarr (`:8989`) & Radarr (`:7878`)**
   - **Media Management → Root Folders**:
     - Sonarr: `/data/tv`
     - Radarr: `/data/movies`
   - **Download Clients → Add → qBittorrent**:
     - Host: `gluetun`, Port: `8081`, Username/Password from step 1.
     - Category: `tv-sonarr` (Sonarr) / `radarr` (Radarr).
   - **Connect → Add → Jellyfin**:
     - Host: `jellyfin`, Port: `8096`, API key from Jellyfin (**Dashboard → API Keys**).
4. **Bazarr (`:6767`)**
   - Connect **Sonarr** (`sonarr:8989`) and **Radarr** (`radarr:7878`) with their API keys and configure your subtitle providers & languages.
5. **Jellyfin (`:8096`) & Infuse (Apple TV)**
   - Add libraries pointing to `/data/movies` and `/data/tv`.
   - In Infuse on Apple TV, add a **Jellyfin** share (`http://rpi.local:8096`) in **Direct Mode**.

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
