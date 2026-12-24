#!/usr/bin/env python3
"""Idempotent clean-slate provisioning script for media-stack.

Configures qBittorrent, Sonarr, Radarr, Prowlarr, Bazarr, and Homepage via
their local REST APIs after `docker compose up -d` without clobbering
existing settings.

Optional environment variables:
  QBIT_MAX_RATIO        (default: 1.0)
  QBIT_MAX_SEEDING_MIN  (default: 720 = 12h)
  JELLYFIN_API_KEY      (optional: wires Jellyfin Connect in Sonarr & Radarr)
  HOST_NAME             (default: rpi.local — used for Homepage href links)
  OVERWRITE_HOMEPAGE    (default: 0 — set to 1 or pass --overwrite-homepage)
"""

import argparse
import json
import os
import pathlib
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request

STACK_DIR = pathlib.Path(__file__).resolve().parent.parent
CFG = STACK_DIR / "config"


def docker_cmd() -> list[str]:
    result = subprocess.run(
        ["docker", "info"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return ["docker"] if result.returncode == 0 else ["sudo", "docker"]


def ensure_qbit_subnet_whitelist() -> None:
    """Whitelist internal Docker bridge subnet (172.16.0.0/12) in qBittorrent.conf."""
    qbit_conf = CFG / "qbittorrent/qBittorrent/qBittorrent.conf"
    for _ in range(30):
        if qbit_conf.is_file():
            break
        time.sleep(1)

    if not qbit_conf.is_file():
        return

    txt = qbit_conf.read_text()
    if re.search(r"^AuthSubnetWhitelistEnabled=true$", txt, re.M):
        return

    print("=== Enabling Docker-bridge-only auth whitelist in qBittorrent.conf ===")
    docker = docker_cmd()
    compose = [*docker, "compose", "-f", str(STACK_DIR / "docker-compose.yml")]
    subprocess.run([*compose, "stop", "qbittorrent"], check=True, stdout=subprocess.DEVNULL)

    txt = qbit_conf.read_text()
    if "[WebUI]" not in txt:
        txt += "\n[WebUI]\nAuthSubnetWhitelist=172.16.0.0/12\nAuthSubnetWhitelistEnabled=true\n"
    else:
        if re.search(r"^AuthSubnetWhitelist=", txt, re.M):
            txt = re.sub(
                r"^AuthSubnetWhitelist=.*$",
                "AuthSubnetWhitelist=172.16.0.0/12",
                txt,
                flags=re.M,
            )
        else:
            txt = txt.replace("[WebUI]\n", "[WebUI]\nAuthSubnetWhitelist=172.16.0.0/12\n", 1)

        if re.search(r"^AuthSubnetWhitelistEnabled=", txt, re.M):
            txt = re.sub(
                r"^AuthSubnetWhitelistEnabled=.*$",
                "AuthSubnetWhitelistEnabled=true",
                txt,
                flags=re.M,
            )
        else:
            txt = txt.replace("[WebUI]\n", "[WebUI]\nAuthSubnetWhitelistEnabled=true\n", 1)

    qbit_conf.write_text(txt)
    subprocess.run([*compose, "start", "qbittorrent"], check=True, stdout=subprocess.DEVNULL)
    time.sleep(3)


def wait_file(path: pathlib.Path, timeout: int = 60) -> str:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if path.is_file() and path.stat().st_size > 0:
            return path.read_text()
        time.sleep(1)
    raise RuntimeError(f"Timed out waiting for {path}")


def wait_http(url: str, headers: dict | None = None, timeout: int = 60) -> tuple[int, str]:
    deadline = time.time() + timeout
    last_err: Exception | None = None
    while time.time() < deadline:
        try:
            req = urllib.request.Request(url, headers=headers or {})
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, resp.read().decode()
        except Exception as exc:
            last_err = exc
            time.sleep(1)
    raise RuntimeError(f"Timed out waiting for {url}: {last_err}")


def api_json(url: str, headers: dict | None = None, method: str = "GET", payload=None):
    hdrs = dict(headers or {})
    data = None
    if payload is not None:
        data = json.dumps(payload).encode()
        hdrs["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    with urllib.request.urlopen(req, timeout=15) as resp:
        body = resp.read().decode()
        return json.loads(body) if body else None


def api_form(url: str, form_pairs: list[tuple[str, str]], headers: dict | None = None) -> int:
    hdrs = dict(headers or {})
    hdrs["Content-Type"] = "application/x-www-form-urlencoded"
    data = urllib.parse.urlencode(form_pairs).encode()
    req = urllib.request.Request(url, data=data, headers=hdrs, method="POST")
    with urllib.request.urlopen(req, timeout=15) as resp:
        return resp.status


def read_xml_key(relpath: str) -> str:
    txt = wait_file(CFG / relpath)
    match = re.search(r"<ApiKey>([^<]+)</ApiKey>", txt)
    if not match:
        raise RuntimeError(f"ApiKey not found in {relpath}")
    return match.group(1).strip()


def read_bazarr_key() -> str:
    txt = wait_file(CFG / "bazarr/config/config.yaml")
    match = re.search(r"apikey:\s*([A-Za-z0-9]+)", txt)
    if not match:
        raise RuntimeError("ApiKey not found in bazarr config.yaml")
    return match.group(1).strip()


def set_field(fields: list[dict], name: str, value) -> None:
    for field in fields:
        if field.get("name") == name:
            field["value"] = value
            return


def configure_qbittorrent(max_ratio: float, max_seeding_min: int) -> None:
    print("=== Configuring qBittorrent ===")
    wait_http("http://127.0.0.1:8081/api/v2/app/preferences")
    qbit_prefs = {
        "save_path": "/data/torrents",
        "temp_path_enabled": True,
        "temp_path": "/data/torrents/incomplete",
        "max_ratio_enabled": True,
        "max_ratio": max_ratio,
        "max_seeding_time_enabled": True,
        "max_seeding_time": max_seeding_min,
        "max_ratio_act": 0,
        "queueing_enabled": False,
        "disk_io_type": 3,
    }
    api_form(
        "http://127.0.0.1:8081/api/v2/app/setPreferences",
        [("json", json.dumps(qbit_prefs))],
    )
    print(f"  qBittorrent preferences applied (ratio={max_ratio}, seed_time={max_seeding_min}m)")


def configure_arr(
    name: str,
    base_url: str,
    api_key: str,
    root_path: str,
    category_field: str,
    category_val: str,
    jellyfin_api_key: str,
) -> None:
    print(f"=== Configuring {name} ===")
    hdr = {"X-Api-Key": api_key}
    wait_http(f"{base_url}/api/v3/system/status", headers=hdr)

    roots = api_json(f"{base_url}/api/v3/rootfolder", headers=hdr)
    if any(r.get("path", "").rstrip("/") == root_path for r in roots):
        print(f"  Root folder {root_path} already configured")
    else:
        api_json(f"{base_url}/api/v3/rootfolder", headers=hdr, method="POST", payload={"path": root_path})
        print(f"  Added root folder {root_path}")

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

    notifs = api_json(f"{base_url}/api/v3/notification", headers=hdr)
    if any(n.get("implementation") == "MediaBrowser" for n in notifs):
        print("  Emby / Jellyfin Connect already configured")
    elif jellyfin_api_key:
        schemas = api_json(f"{base_url}/api/v3/notification/schema", headers=hdr)
        tmpl = next(s for s in schemas if s.get("implementation") == "MediaBrowser")
        tmpl["name"] = "Emby / Jellyfin"
        for flag in (
            "onDownload",
            "onUpgrade",
            "onRename",
            "onMovieDelete",
            "onMovieFileDelete",
            "onMovieFileDeleteForUpgrade",
            "onImportComplete",
            "onSeriesDelete",
            "onEpisodeFileDelete",
            "onEpisodeFileDeleteForUpgrade",
        ):
            if flag in tmpl:
                tmpl[flag] = True
        set_field(tmpl["fields"], "host", "jellyfin")
        set_field(tmpl["fields"], "port", 8096)
        set_field(tmpl["fields"], "useSsl", False)
        set_field(tmpl["fields"], "apiKey", jellyfin_api_key)
        set_field(tmpl["fields"], "updateLibrary", True)
        api_json(f"{base_url}/api/v3/notification", headers=hdr, method="POST", payload=tmpl)
        print("  Added Emby / Jellyfin Connect (jellyfin:8096)")
    else:
        print("  Jellyfin Connect skipped (pass JELLYFIN_API_KEY=... to auto-wire)")


def configure_prowlarr(prowlarr_key: str, sonarr_key: str, radarr_key: str) -> None:
    print("=== Configuring Prowlarr ===")
    hdr = {"X-Api-Key": prowlarr_key}
    wait_http("http://127.0.0.1:9696/api/v1/system/status", headers=hdr)

    tags = api_json("http://127.0.0.1:9696/api/v1/tag", headers=hdr)
    vpn_tag = next((t for t in tags if t.get("label") == "vpn"), None)
    if not vpn_tag:
        vpn_tag = api_json(
            "http://127.0.0.1:9696/api/v1/tag",
            headers=hdr,
            method="POST",
            payload={"label": "vpn"},
        )
        print("  Created 'vpn' tag")

    proxies = api_json("http://127.0.0.1:9696/api/v1/indexerproxy", headers=hdr)
    has_gluetun = any(
        any(f.get("name") == "host" and f.get("value") == "gluetun" for f in p.get("fields", []))
        for p in proxies
    )
    if has_gluetun:
        print("  Gluetun HTTP proxy already configured")
    else:
        schemas = api_json("http://127.0.0.1:9696/api/v1/indexerproxy/schema", headers=hdr)
        tmpl = next(s for s in schemas if s.get("implementation") == "Http")
        tmpl["name"] = "Gluetun VPN"
        tmpl["tags"] = [vpn_tag["id"]]
        set_field(tmpl["fields"], "host", "gluetun")
        set_field(tmpl["fields"], "port", 8888)
        api_json("http://127.0.0.1:9696/api/v1/indexerproxy", headers=hdr, method="POST", payload=tmpl)
        print("  Added Gluetun VPN HTTP proxy (gluetun:8888, tag=vpn)")

    apps = api_json("http://127.0.0.1:9696/api/v1/applications", headers=hdr)
    app_schemas = None
    for impl, app_name, app_url, app_key in [
        ("Sonarr", "Sonarr", "http://sonarr:8989", sonarr_key),
        ("Radarr", "Radarr", "http://radarr:7878", radarr_key),
    ]:
        if any(a.get("implementation") == impl for a in apps):
            print(f"  Prowlarr -> {app_name} app already configured")
            continue
        if app_schemas is None:
            app_schemas = api_json("http://127.0.0.1:9696/api/v1/applications/schema", headers=hdr)
        tmpl = next(s for s in app_schemas if s.get("implementation") == impl)
        tmpl["name"] = app_name
        tmpl["syncLevel"] = "fullSync"
        set_field(tmpl["fields"], "prowlarrUrl", "http://prowlarr:9696")
        set_field(tmpl["fields"], "baseUrl", app_url)
        set_field(tmpl["fields"], "apiKey", app_key)
        api_json("http://127.0.0.1:9696/api/v1/applications", headers=hdr, method="POST", payload=tmpl)
        print(f"  Linked Prowlarr -> {app_name} ({app_url})")


def configure_bazarr(bazarr_key: str, sonarr_key: str, radarr_key: str) -> None:
    print("=== Configuring Bazarr ===")
    hdr = {"X-API-KEY": bazarr_key}
    wait_http("http://127.0.0.1:6767/api/system/status", headers=hdr)

    existing_profiles = api_json("http://127.0.0.1:6767/api/system/languages/profiles", headers=hdr)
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

    existing_providers = {
        p["name"]
        for p in api_json("http://127.0.0.1:6767/api/providers", headers=hdr).get("data", [])
    }
    default_providers = {"yifysubtitles", "tvsubtitles", "supersubtitles", "bsplayer", "subf2m"}
    merged_providers = sorted(existing_providers | default_providers)

    existing_langs = [
        lang["code2"]
        for lang in api_json("http://127.0.0.1:6767/api/system/languages", headers=hdr)
        if lang.get("enabled")
    ]
    merged_langs = sorted(set(existing_langs) | {"en"})

    form: list[tuple[str, str]] = [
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
        form.append(("languages-enabled", code))
    if profiles_payload is not None:
        form.append(("languages-profiles", json.dumps(profiles_payload)))
    for prov in merged_providers:
        form.append(("settings-general-enabled_providers", prov))

    api_form("http://127.0.0.1:6767/api/system/settings", form, headers=hdr)
    for tid in ("update_series", "update_movies"):
        try:
            api_form("http://127.0.0.1:6767/api/system/tasks", [("taskid", tid)], headers=hdr)
        except Exception:
            pass
    print(f"  Bazarr wired (providers={', '.join(merged_providers)})")


def configure_homepage(
    host_name: str,
    sonarr_key: str,
    radarr_key: str,
    prowlarr_key: str,
    bazarr_key: str,
    overwrite: bool,
) -> None:
    print("=== Configuring Homepage ===")
    hp_dir = CFG / "homepage"
    hp_dir.mkdir(parents=True, exist_ok=True)

    def write_hp(filename: str, content: str, mode: int = 0o644) -> None:
        target = hp_dir / filename
        if target.exists() and not overwrite:
            print(f"  homepage/{filename} already exists (keeping existing)")
            return
        target.write_text(content)
        target.chmod(mode)
        print(f"  Wrote homepage/{filename}")

    write_hp(
        "settings.yaml",
        """title: Pi Media Stack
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
""",
    )

    write_hp(
        "widgets.yaml",
        """- resources:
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
""",
    )

    write_hp(
        "docker.yaml",
        """rpi:
  socket: /var/run/docker.sock
""",
    )

    write_hp("bookmarks.yaml", "[]\n")

    write_hp(
        "services.yaml",
        f"""- Media & Downloads:
    - Jellyfin:
        icon: jellyfin.png
        href: http://{host_name}:8096
        description: Media Server (Infuse)
        server: rpi
        container: jellyfin
        siteMonitor: http://jellyfin:8096

    - qBittorrent:
        icon: qbittorrent.png
        href: http://{host_name}:8081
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
        href: http://{host_name}:8989
        description: TV Shows
        server: rpi
        container: sonarr
        widget:
          type: sonarr
          url: http://sonarr:8989
          key: {sonarr_key}

    - Radarr:
        icon: radarr.png
        href: http://{host_name}:7878
        description: Movies
        server: rpi
        container: radarr
        widget:
          type: radarr
          url: http://radarr:7878
          key: {radarr_key}

    - Prowlarr:
        icon: prowlarr.png
        href: http://{host_name}:9696
        description: Indexers
        server: rpi
        container: prowlarr
        widget:
          type: prowlarr
          url: http://prowlarr:9696
          key: {prowlarr_key}

    - Bazarr:
        icon: bazarr.png
        href: http://{host_name}:6767
        description: Subtitles
        server: rpi
        container: bazarr
        widget:
          type: bazarr
          url: http://bazarr:6767
          key: {bazarr_key}
""",
        mode=0o600,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Idempotent provisioning for media-stack.")
    parser.add_argument(
        "--overwrite-homepage",
        action="store_true",
        default=os.environ.get("OVERWRITE_HOMEPAGE") == "1",
        help="Regenerate Homepage YAML files even if they already exist.",
    )
    args = parser.parse_args()

    max_ratio = float(os.environ.get("QBIT_MAX_RATIO", "1.0"))
    max_seeding_min = int(os.environ.get("QBIT_MAX_SEEDING_MIN", "720"))
    jellyfin_api_key = os.environ.get("JELLYFIN_API_KEY", "").strip()
    host_name = os.environ.get("HOST_NAME", "rpi.local")

    ensure_qbit_subnet_whitelist()
    configure_qbittorrent(max_ratio, max_seeding_min)

    sonarr_key = read_xml_key("sonarr/config.xml")
    radarr_key = read_xml_key("radarr/config.xml")
    prowlarr_key = read_xml_key("prowlarr/config.xml")
    bazarr_key = read_bazarr_key()

    configure_arr("Sonarr", "http://127.0.0.1:8989", sonarr_key, "/data/tv", "tvCategory", "tv-sonarr", jellyfin_api_key)
    configure_arr("Radarr", "http://127.0.0.1:7878", radarr_key, "/data/movies", "movieCategory", "radarr", jellyfin_api_key)
    configure_prowlarr(prowlarr_key, sonarr_key, radarr_key)
    configure_bazarr(bazarr_key, sonarr_key, radarr_key)
    configure_homepage(host_name, sonarr_key, radarr_key, prowlarr_key, bazarr_key, args.overwrite_homepage)

    print("=== Provisioning complete ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())
