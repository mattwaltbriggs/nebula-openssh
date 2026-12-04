#!/usr/bin/env python3
"""Report webcam URLs that use a numeric IP instead of nebula.local.

Read-only: waits for Moonraker, reads /server/webcams/list and logs a
warning for each stream or snapshot URL whose host is a bare IPv4 address.
Nothing is changed.
"""

import ipaddress
import json
import time
import urllib.parse
import urllib.request
from datetime import datetime

MOONRAKER = "http://127.0.0.1:7125"
LIST_PATH = "/server/webcams/list"
EXPECTED_HOST = "nebula.local"
WAIT_SECONDS = 300
LOG = "/var/log/webcam_check.log"


def log(msg):
    line = f"{datetime.now():%Y-%m-%d %H:%M:%S} {msg}"
    print(line, flush=True)
    with open(LOG, "a") as f:
        f.write(line + "\n")


def fetch_webcams():
    with urllib.request.urlopen(MOONRAKER + LIST_PATH, timeout=5) as r:
        data = json.loads(r.read().decode())
    if isinstance(data, dict) and isinstance(data.get("result"), dict):
        data = data["result"]
    return data.get("webcams", [])


def is_ip_literal(host):
    try:
        ipaddress.IPv4Address(host)
        return True
    except ValueError:
        return False


def main():
    deadline = time.time() + WAIT_SECONDS
    webcams = None
    while time.time() < deadline:
        try:
            webcams = fetch_webcams()
            break
        except Exception:
            time.sleep(5)
    if webcams is None:
        log(f"webcam check: Moonraker not reachable after {WAIT_SECONDS}s, skipped")
        return

    warned = 0
    for cam in webcams:
        for field in ("stream_url", "snapshot_url"):
            url = cam.get(field) or ""
            host = urllib.parse.urlsplit(url).hostname or ""
            if is_ip_literal(host):
                warned += 1
                log(f"WARNING webcam '{cam.get('name')}' {field} uses numeric IP "
                    f"{host}; expected {EXPECTED_HOST}")
    if warned == 0:
        log(f"webcam check: {len(webcams)} webcam(s) OK, no numeric IP URLs")


if __name__ == "__main__":
    main()
