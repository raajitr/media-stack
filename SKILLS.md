# SKILLS.md — Manual & Interactive Runbooks (media-stack)

Procedures that require browser UI steps, Surfshark portal actions, or physical/recovery workflows.

---

## Skill 1: Generate Surfshark WireGuard Credentials for `.env`

1. Log into the **Surfshark web portal** → **VPN → Manual setup → Router → WireGuard**.
2. Name the key pair (e.g. `rpi-media`) → **Next** → **Generate a new key pair**.
   - Copy the **Private key** immediately (Surfshark only displays it once).
3. Open the **Locations** tab, pick any location, and download its `.conf` file.
4. Copy values from the `[Interface]` section into `~/media-stack/.env` (`chmod 600`):
   - `WIREGUARD_PRIVATE_KEY` = `PrivateKey`
   - `WIREGUARD_ADDRESSES` = IPv4 CIDR only from `Address` (e.g. `10.14.0.2/16`)
   - `VPN_SERVER_COUNTRIES` = comma-separated countries (e.g. `United Kingdom` or `United Kingdom,Netherlands,Switzerland`)
   *(Surfshark uses the same key and interface IP across all server countries.)*

---

## Skill 2: Verify VPN Tunnel & Check for IP Leaks

Confirm `qbittorrent` is exiting through Surfshark (not your home ISP):

```bash
docker exec qbittorrent curl -s https://ipinfo.io/json
```

The live VPN IP and country also appear on the **Gluetun VPN** card in Homepage (`http://rpi.local:3000`).

---

## Skill 3: Clean-Slate Provisioning (Brand-New Setup Without a Backup)

Run the automated provisioning script after `docker compose up -d`:

```bash
cd ~/media-stack
./scripts/configure.sh
```

`configure.sh` automatically wires qBittorrent (`/data/torrents`, `172.16.0.0/12` subnet bypass, 1.0 ratio / 12h seeding limit), Sonarr & Radarr (root folders + qBittorrent client), Prowlarr (Sonarr/Radarr sync + Gluetun `vpn` proxy), Bazarr (Sonarr/Radarr + English profile + 5 free providers), and Homepage.

Then complete only the personal/interactive items:

1. **qBittorrent (`http://rpi.local:8081`):** Get temp password (`docker logs qbittorrent | grep -i password`) and set your permanent password in **Options → Web UI**.
2. **Sonarr (`:8989`), Radarr (`:7878`), Prowlarr (`:9696`):** Create your Forms login; add indexers in Prowlarr (tag `vpn` on any you want routed via Surfshark).
3. **Jellyfin (`:8096`) & Infuse (Apple TV):** Add **Movies** (`/data/movies`) and **Shows** (`/data/tv`) libraries, create a Jellyfin API key (**Dashboard → API Keys**), and re-run `JELLYFIN_API_KEY=<key> ./scripts/configure.sh` to auto-wire Jellyfin Connect in Sonarr & Radarr. In **Infuse**, add `http://rpi.local:8096` (**Direct Mode**).

---

## Skill 4: Zero-Click Restore on a Freshly Flashed or New Pi

Prerequisites: external 2TB `ext4` drive (`LABEL=STORAGE`) plugged into a **blue USB 3.0 port**.

```bash
# 1. Base Pi packages, Docker, Tailscale (from rpi-infra)
~/rpi-infra/scripts/bootstrap.sh

# 2. Safe non-destructive mount of /mnt/storage + Samba share
~/rpi-infra/scripts/setup_storage.sh
sudo smbpasswd -a pi

# 3. Clone media-stack and restore latest backup (.env + all app configs)
git clone https://github.com/raajitr/media-stack.git ~/media-stack
~/media-stack/scripts/restore.sh
~/media-stack/scripts/install_backup_timer.sh
```

---

## Skill 5: Manually Updating Gluetun (Excluded from Watchtower)

Because `qbittorrent` shares `gluetun`'s network namespace, update both cleanly together:

```bash
cd ~/media-stack
docker compose pull gluetun
docker compose up -d gluetun qbittorrent
docker exec qbittorrent curl -s https://ipinfo.io/json
```

---

## Skill 6: Homepage Live Widgets (qBittorrent / Jellyfin)

`~/media-stack/config/homepage/services.yaml` (`chmod 600`, gitignored, backed up automatically) wires live widgets over the internal `media` Docker network. Homepage reloads YAML changes automatically within a few seconds.

- **qBittorrent live speeds without storing a plaintext password:**
  1. Stop `qbittorrent` (`docker compose stop qbittorrent`) and enable Docker-bridge-only subnet bypass under `[WebUI]` in `~/media-stack/config/qbittorrent/qBittorrent/qBittorrent.conf`:
     ```ini
     AuthSubnetWhitelist=172.16.0.0/12
     AuthSubnetWhitelistEnabled=true
     ```
     *(LAN and Tailscale browsers still require your qBittorrent login.)*
  2. Start `qbittorrent` and configure the widget in `services.yaml`:
     ```yaml
     widget:
       type: qbittorrent
       url: http://gluetun:8081
       enableLeechProgress: true
     ```
- **Jellyfin library & stream stats (optional):** add under `Jellyfin` in `services.yaml`:
  ```yaml
  widget:
    type: jellyfin
    url: http://jellyfin:8096
    key: YOUR_JELLYFIN_API_KEY
    enableBlocks: true
  ```
