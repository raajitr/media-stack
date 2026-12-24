#!/usr/bin/env bash
# Idempotent clean-slate provisioning script for media-stack.
# Configures qBittorrent, Sonarr, Radarr, Prowlarr, Bazarr, and Homepage via
# their local APIs after `docker compose up -d` without clobbering existing settings.
#
# Optional environment variables:
#   QBIT_MAX_RATIO        (default: 1.0)
#   QBIT_MAX_SEEDING_MIN  (default: 720 = 12h)
#   JELLYFIN_API_KEY      (optional: wires Jellyfin Connect in Sonarr & Radarr)
#   HOST_NAME             (default: rpi.local — used for Homepage href links)
#   OVERWRITE_HOMEPAGE    (default: 0 — set to 1 to regenerate Homepage YAML files)
set -euo pipefail

STACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export STACK_DIR
export QBIT_MAX_RATIO="${QBIT_MAX_RATIO:-1.0}"
export QBIT_MAX_SEEDING_MIN="${QBIT_MAX_SEEDING_MIN:-720}"
export JELLYFIN_API_KEY="${JELLYFIN_API_KEY:-}"
export HOST_NAME="${HOST_NAME:-rpi.local}"
export OVERWRITE_HOMEPAGE="${OVERWRITE_HOMEPAGE:-0}"

if [[ "${1:-}" == "--overwrite-homepage" ]]; then
  export OVERWRITE_HOMEPAGE=1
fi

if docker info >/dev/null 2>&1; then
  DOCKER=(docker)
else
  DOCKER=(sudo docker)
fi

# 1. Ensure qBittorrent whitelists internal Docker bridge subnet (172.16.0.0/12)
#    so Homepage and local automation can query its API without plaintext passwords.
QBIT_CONF="${STACK_DIR}/config/qbittorrent/qBittorrent/qBittorrent.conf"
for _ in $(seq 1 30); do
  [[ -f "${QBIT_CONF}" ]] && break
  sleep 1
done

if [[ -f "${QBIT_CONF}" ]] && ! grep -q '^AuthSubnetWhitelistEnabled=true' "${QBIT_CONF}"; then
  echo "=== Enabling Docker-bridge-only auth whitelist in qBittorrent.conf ==="
  "${DOCKER[@]}" compose -f "${STACK_DIR}/docker-compose.yml" stop qbittorrent >/dev/null
  python3 - "${QBIT_CONF}" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
txt = p.read_text()
if "[WebUI]" not in txt:
    txt += "\n[WebUI]\nAuthSubnetWhitelist=172.16.0.0/12\nAuthSubnetWhitelistEnabled=true\n"
else:
    if re.search(r"^AuthSubnetWhitelist=", txt, re.M):
        txt = re.sub(r"^AuthSubnetWhitelist=.*$", "AuthSubnetWhitelist=172.16.0.0/12", txt, flags=re.M)
    else:
        txt = txt.replace("[WebUI]\n", "[WebUI]\nAuthSubnetWhitelist=172.16.0.0/12\n", 1)
    if re.search(r"^AuthSubnetWhitelistEnabled=", txt, re.M):
        txt = re.sub(r"^AuthSubnetWhitelistEnabled=.*$", "AuthSubnetWhitelistEnabled=true", txt, flags=re.M)
    else:
        txt = txt.replace("[WebUI]\n", "[WebUI]\nAuthSubnetWhitelistEnabled=true\n", 1)
p.write_text(txt)
PY
  "${DOCKER[@]}" compose -f "${STACK_DIR}/docker-compose.yml" start qbittorrent >/dev/null
  sleep 3
fi

# 2. Configure all services idempotently via local REST APIs
python3 - <<'PY'
import json
import os
import pathlib
import re
import time
import urllib.error
import urllib.parse
import urllib.request

STACK_DIR = pathlib.Path(os.environ["STACK_DIR"])
CFG = STACK_DIR / "config"
HOST_NAME = os.environ["HOST_NAME"]
QBIT_MAX_RATIO = float(os.environ["QBIT_MAX_RATIO"])
QBIT_MAX_SEEDING_MIN = int(os.environ["QBIT_MAX_SEEDING_MIN"])
JELLYFIN_API_KEY = os.environ["JELLYFIN_API_KEY"].strip()
OVERWRITE_HOMEPAGE = os.environ["OVERWRITE_HOMEPAGE"] == "1"


def wait_file(path: pathlib.Path, timeout: int = 60) -> str:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if path.is_file() and path.stat().st_size > 0:
            return path.read_text()
        time.sleep(1)
    raise RuntimeError(f"Timed out waiting for {path}")


def wait_http(url: str, headers=None, timeout: int = 60):
    deadline = time.time() + timeout
    last_err = None
    while time.time() < deadline:
        try:
            req = urllib.request.Request(url, headers=headers or {})
            with urllib.request.urlopen(req, timeout=5) as r:
                return r.status, r.read().decode()
        except Exception as exc:
            last_err = exc
            time.sleep(1)
    raise RuntimeError(f"Timed out waiting for {url}: {last_err}")


def api_json(url: str, headers=None, method: str = "GET", payload=None):
    hdrs = dict(headers or {})
    data = None
    if payload is not None:
        data = json.dumps(payload).encode()
        hdrs["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    with urllib.request.urlopen(req, timeout=15) as r:
        body = r.read().decode()
        return json.loads(body) if body else None


def api_form(url: str, form_pairs, headers=None):
    hdrs = dict(headers or {})
    hdrs["Content-Type"] = "application/x-www-form-urlencoded"
    data = urllib.parse.urlencode(form_pairs).encode()
    req = urllib.request.Request(url, data=data, headers=hdrs, method="POST")
    with urllib.request.urlopen(req, timeout=15) as r:
        return r.status


def xml_key(relpath: str) -> str:
    txt = wait_file(CFG / relpath)
    m = re.search(r"<ApiKey>([^<]+)</ApiKey>", txt)
    if not m:
        raise RuntimeError(f"ApiKey not found in {relpath}")
    return m.group(1).strip()


def bazarr_key() -> str:
    txt = wait_file(CFG / "bazarr/config/config.yaml")
    m = re.search(r"apikey:\s*([A-Za-z0-9]+)", txt)
    if not m:
        raise RuntimeError("ApiKey not found in bazarr config.yaml")
    return m.group(1).strip()


def set_field(fields, name, value):
    for f in fields:
        if f.get("name") == name:
            f["value"] = value
            return


# --- qBittorrent ---
print("=== Configuring qBittorrent ===")
wait_http("http://127.0.0.1:8081/api/v2/app/preferences")
qbit_prefs = {
    "save_path": "/data/torrents",
    "temp_path_enabled": True,
    "temp_path": "/data/torrents/incomplete",
    "max_ratio_enabled": True,
    "max_ratio": QBIT_MAX_RATIO,
    "max_seeding_time_enabled": True,
    "max_seeding_time": QBIT_MAX_SEEDING_MIN,
    "max_ratio_act": 0,
    "queueing_enabled": False,
    "disk_io_type": 3,
}
api_form(
    "http://127.0.0.1:8081/api/v2/app/setPreferences",
    [("json", json.dumps(qbit_prefs))],
)
print(f"  qBittorrent preferences applied (ratio={QBIT_MAX_RATIO}, seed_time={QBIT_MAX_SEEDING_MIN}m)")

# --- Sonarr & Radarr ---
sonarr_key = xml_key("sonarr/config.xml")
radarr_key = xml_key("radarr/config.xml")
prowlarr_key = xml_key("prowlarr/config.xml")
b_key = bazarr_key()


def configure_arr(name: str, base_url: str, api_key: str, root_path: str, category_field: str, category_val: str):
    print(f"=== Configuring {name} ===")
    hdr = {"X-Api-Key": api_key}
    wait_http(f"{base_url}/api/v3/system/status", headers=hdr)

    # Root folder
    roots = api_json(f"{base_url}/api/v3/rootfolder", headers=hdr)
    if any(r.get("path", "").rstrip("/") == root_path for r in roots):
        print(f"  Root folder {root_path} already configured")
    else:
        api_json(f"{base_url}/api/v3/rootfolder", headers=hdr, method="POST", payload={"path": root_path})
        print(f"  Added root folder {root_path}")

    # qBittorrent download client
    clients = api_json(f"{base_url}/api/v3/downloadclient", headers=hdr)
    if any(c.get("implementation") == "QBittorrent" for c in clients):
        print("  qBittorrent download client already configured")
    else:
        schemas = api_json(f"{base_url}/api/v3/downloadclient/schema", headers=hdr)
        tmpl = next(s for s in schemas if s.get("implementation") == "QBittorrent")
        tmpl["name"] = "qBittorrent"
        tmpl["enable"] = True
        tmpl["removeCompletedDownloads"] = True
        tmpl["removeFailedDownloads"] = True
        set_field(tmpl["fields"], "host", "gluetun")
        set_field(tmpl["fields"], "port", 8081)
        set_field(tmpl["fields"], "useSsl", False)
        set_field(tmpl["fields"], category_field, category_val)
        api_json(f"{base_url}/api/v3/downloadclient", headers=hdr, method="POST", payload=tmpl)
        print(f"  Added qBittorrent download client (gluetun:8081, category={category_val})")

    # Optional Jellyfin Connect notification
    notifs = api_json(f"{base_url}/api/v3/notification", headers=hdr)
    if any(n.get("implementation") == "MediaBrowser" for n in notifs):
        print("  Emby / Jellyfin Connect already configured")
    elif JELLYFIN_API_KEY:
        schemas = api_json(f"{base_url}/api/v3/notification/schema", headers=hdr)
        tmpl = next(s for s in schemas if s.get("implementation") == "MediaBrowser")
        tmpl["name"] = "Emby / Jellyfin"
        for flag in ("onDownload", "onUpgrade", "onRename", "onMovieDelete", "onMovieFileDelete",
                     "onMovieFileDeleteForUpgrade", "onImportComplete", "onSeriesDelete",
                     "onEpisodeFileDelete", "onEpisodeFileDeleteForUpgrade"):
            if flag in tmpl:
                tmpl[flag] = True
        set_field(tmpl["fields"], "host", "jellyfin")
        set_field(tmpl["fields"], "port", 8096)
        set_field(tmpl["fields"], "useSsl", False)
        set_field(tmpl["fields"], "apiKey", JELLYFIN_API_KEY)
        set_field(tmpl["fields"], "updateLibrary", True)
        api_json(f"{base_url}/api/v3/notification", headers=hdr, method="POST", payload=tmpl)
        print("  Added Emby / Jellyfin Connect (jellyfin:8096)")
    else:
        print("  Jellyfin Connect skipped (pass JELLYFIN_API_KEY=... to auto-wire)")


configure_arr("Sonarr", "http://127.0.0.1:8989", sonarr_key, "/data/tv", "tvCategory", "tv-sonarr")
configure_arr("Radarr", "http://127.0.0.1:7878", radarr_key, "/data/movies", "movieCategory", "radarr")

# --- Prowlarr ---
print("=== Configuring Prowlarr ===")
p_hdr = {"X-Api-Key": prowlarr_key}
wait_http("http://127.0.0.1:9696/api/v1/system/status", headers=p_hdr)

# Ensure 'vpn' tag exists
tags = api_json("http://127.0.0.1:9696/api/v1/tag", headers=p_hdr)
vpn_tag = next((t for t in tags if t.get("label") == "vpn"), None)
if not vpn_tag:
    vpn_tag = api_json("http://127.0.0.1:9696/api/v1/tag", headers=p_hdr, method="POST", payload={"label": "vpn"})
    print("  Created 'vpn' tag")

# Ensure Gluetun HTTP proxy exists
proxies = api_json("http://127.0.0.1:9696/api/v1/indexerproxy", headers=p_hdr)
if any(
    any(f.get("name") == "host" and f.get("value") == "gluetun" for f in p.get("fields", []))
    for p in proxies
):
    print("  Gluetun HTTP proxy already configured")
else:
    p_schemas = api_json("http://127.0.0.1:9696/api/v1/indexerproxy/schema", headers=p_hdr)
    tmpl = next(s for s in p_schemas if s.get("implementation") == "Http")
    tmpl["name"] = "Gluetun VPN"
    tmpl["tags"] = [vpn_tag["id"]]
    set_field(tmpl["fields"], "host", "gluetun")
    set_field(tmpl["fields"], "port", 8888)
    api_json("http://127.0.0.1:9696/api/v1/indexerproxy", headers=p_hdr, method="POST", payload=tmpl)
    print("  Added Gluetun VPN HTTP proxy (gluetun:8888, tag=vpn)")

# Ensure Sonarr & Radarr apps are linked
apps = api_json("http://127.0.0.1:9696/api/v1/applications", headers=p_hdr)
app_schemas = None
for impl, app_name, app_url, app_key in [
    ("Sonarr", "Sonarr", "http://sonarr:8989", sonarr_key),
    ("Radarr", "Radarr", "http://radarr:7878", radarr_key),
]:
    if any(a.get("implementation") == impl for a in apps):
        print(f"  Prowlarr -> {app_name} app already configured")
        continue
    if app_schemas is None:
        app_schemas = api_json("http://127.0.0.1:9696/api/v1/applications/schema", headers=p_hdr)
    tmpl = next(s for s in app_schemas if s.get("implementation") == impl)
    tmpl["name"] = app_name
    tmpl["syncLevel"] = "fullSync"
    set_field(tmpl["fields"], "prowlarrUrl", "http://prowlarr:9696")
    set_field(tmpl["fields"], "baseUrl", app_url)
    set_field(tmpl["fields"], "apiKey", app_key)
    api_json("http://127.0.0.1:9696/api/v1/applications", headers=p_hdr, method="POST", payload=tmpl)
    print(f"  Linked Prowlarr -> {app_name} ({app_url})")

# --- Bazarr ---
print("=== Configuring Bazarr ===")
b_hdr = {"X-API-KEY": b_key}
wait_http("http://127.0.0.1:6767/api/system/status", headers=b_hdr)

existing_profiles = api_json("http://127.0.0.1:6767/api/system/languages/profiles", headers=b_hdr)
en_profile = next((p for p in existing_profiles if p.get("name") == "English"), None)
if en_profile:
    en_profile_id = en_profile["profileId"]
    profiles_payload = None
    print(f"  Bazarr 'English' profile already exists (id={en_profile_id})")
else:
    en_profile_id = max((p["profileId"] for p in existing_profiles), default=0) + 1
    profiles_payload = existing_profiles + [{
        "profileId": en_profile_id,
        "name": "English",
        "cutoff": 1,
        "items": [{"id": 1, "language": "en", "audio_exclude": "False", "hi": "False", "forced": "False"}],
        "mustContain": [],
        "mustNotContain": [],
        "originalFormat": False,
        "tag": None,
    }]

existing_providers = {p["name"] for p in api_json("http://127.0.0.1:6767/api/providers", headers=b_hdr).get("data", [])}
default_providers = {"yifysubtitles", "tvsubtitles", "supersubtitles", "bsplayer", "subf2m"}
merged_providers = sorted(existing_providers | default_providers)

existing_langs = [
    lang["code2"]
    for lang in api_json("http://127.0.0.1:6767/api/system/languages", headers=b_hdr)
    if lang.get("enabled")
]
merged_langs = sorted(set(existing_langs) | {"en"})

b_form = [
    ("settings-general-use_sonarr", "true"),
    ("settings-sonarr-ip", "sonarr"),
    ("settings-sonarr-port", "8989"),
    ("settings-sonarr-base_url", ""),
    ("settings-sonarr-ssl", "false"),
    ("settings-sonarr-apikey", sonarr_key),
    ("settings-general-use_radarr", "true"),
    ("settings-radarr-ip", "radarr"),
    ("settings-radarr-port", "7878"),
    ("settings-radarr-base_url", ""),
    ("settings-radarr-ssl", "false"),
    ("settings-radarr-apikey", radarr_key),
    ("settings-general-serie_default_enabled", "true"),
    ("settings-general-serie_default_profile", str(en_profile_id)),
    ("settings-general-movie_default_enabled", "true"),
    ("settings-general-movie_default_profile", str(en_profile_id)),
    ("settings-general-use_embedded_subs", "true"),
    ("settings-general-adaptive_searching", "true"),
]
for code in merged_langs:
    b_form.append(("languages-enabled", code))
if profiles_payload is not None:
    b_form.append(("languages-profiles", json.dumps(profiles_payload)))
for prov in merged_providers:
    b_form.append(("settings-general-enabled_providers", prov))

api_form("http://127.0.0.1:6767/api/system/settings", b_form, headers=b_hdr)
for tid in ("update_series", "update_movies"):
    try:
        api_form("http://127.0.0.1:6767/api/system/tasks", [("taskid", tid)], headers=b_hdr)
    except Exception:
        pass
print(f"  Bazarr wired (providers={', '.join(merged_providers)})")

# --- Homepage ---
print("=== Configuring Homepage ===")
hp_dir = CFG / "homepage"
hp_dir.mkdir(parents=True, exist_ok=True)


def write_hp(filename: str, content: str, mode: int = 0o644):
    target = hp_dir / filename
    if target.exists() and not OVERWRITE_HOMEPAGE:
        print(f"  homepage/{filename} already exists (keeping existing)")
        return
    target.write_text(content)
    target.chmod(mode)
    print(f"  Wrote homepage/{filename}")


write_hp("settings.yaml", """title: Pi Media Stack
theme: dark
color: slate
headerStyle: clean
layout:
  Media & Downloads:
    style: row
    columns: 3
  Automation (*arr):
    style: row
    columns: 4
""")

write_hp("widgets.yaml", """- resources:
    label: Raspberry Pi 5
    cpu: true
    memory: true
    cputemp: true
    disk: /mnt/storage
- datetime:
    text_size: xl
    format:
      dateStyle: short
      timeStyle: short
      hourCycle: h23
""")

write_hp("docker.yaml", """rpi:
  socket: /var/run/docker.sock
""")

write_hp("bookmarks.yaml", "[]\n")

write_hp("services.yaml", f"""- Media & Downloads:
    - Jellyfin:
        icon: jellyfin.png
        href: http://{HOST_NAME}:8096
        description: Media Server (Infuse)
        server: rpi
        container: jellyfin
        siteMonitor: http://jellyfin:8096

    - qBittorrent:
        icon: qbittorrent.png
        href: http://{HOST_NAME}:8081
        description: Torrent Client (Surfshark VPN)
        server: rpi
        container: qbittorrent
        widget:
          type: qbittorrent
          url: http://gluetun:8081
          enableLeechProgress: true

    - Gluetun VPN:
        icon: gluetun.png
        description: Surfshark WireGuard Tunnel
        server: rpi
        container: gluetun
        widget:
          type: gluetun
          url: http://gluetun:8000
          version: 2
          fields: ["public_ip", "country"]

- Automation (*arr):
    - Sonarr:
        icon: sonarr.png
        href: http://{HOST_NAME}:8989
        description: TV Shows
        server: rpi
        container: sonarr
        widget:
          type: sonarr
          url: http://sonarr:8989
          key: {sonarr_key}

    - Radarr:
        icon: radarr.png
        href: http://{HOST_NAME}:7878
        description: Movies
        server: rpi
        container: radarr
        widget:
          type: radarr
          url: http://radarr:7878
          key: {radarr_key}

    - Prowlarr:
        icon: prowlarr.png
        href: http://{HOST_NAME}:9696
        description: Indexers
        server: rpi
        container: prowlarr
        widget:
          type: prowlarr
          url: http://prowlarr:9696
          key: {prowlarr_key}

    - Bazarr:
        icon: bazarr.png
        href: http://{HOST_NAME}:6767
        description: Subtitles
        server: rpi
        container: bazarr
        widget:
          type: bazarr
          url: http://bazarr:6767
          key: {b_key}
""", mode=0o600)

print("=== Provisioning complete ===")
PY
