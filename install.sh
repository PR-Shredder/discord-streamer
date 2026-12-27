#!/bin/bash
# Run on the Proxmox host (creates an LXC) or inside a Debian/Ubuntu VM.
set -euo pipefail

write_files() {
cat > Dockerfile <<'__EOF__'
FROM mcr.microsoft.com/playwright/python:v1.55.0-noble
RUN apt-get update && apt-get install -y --no-install-recommends x11vnc novnc websockify xvfb && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir playwright==1.55.0 zstandard
WORKDIR /app
COPY main.py state.py test_state.py start.sh ./
RUN python test_state.py
CMD ["bash", "start.sh"]
__EOF__
cat > docker-compose.yml <<'__EOF__'
services:
  streamer:
    build: .
    restart: unless-stopped
    shm_size: 1gb
    ports: ["6080:6080"]   # noVNC, LAN only: never forward this
    env_file: .env
    volumes: ["./data:/data"]
__EOF__
cat > start.sh <<'__EOF__'
#!/bin/bash
set -e
: "${VNC_PASSWORD:?set VNC_PASSWORD in .env}"
export DISPLAY=:99
rm -f /tmp/.X99-lock /data/profile/Singleton*
Xvfb :99 -screen 0 1280x720x24 &
sleep 2
x11vnc -display :99 -forever -shared -passwd "$VNC_PASSWORD" -quiet &
websockify --web /usr/share/novnc 6080 localhost:5900 &
exec python -u main.py
__EOF__
cat > state.py <<'__EOF__'
"""Tracks which voice channels our own account is in, from gateway events."""


class VoiceState:
    def __init__(self):
        self.me = None
        self.channels = {}  # guild_id (None = DM/group call) -> channel_id

    def handle(self, msg):
        t, d = msg.get("t"), msg.get("d")
        if t == "READY":
            self.me = d["user"]["id"]
            self.channels = {}
        if t in ("READY", "READY_SUPPLEMENTAL"):
            for g in d.get("guilds", []):
                for v in g.get("voice_states", []):
                    self._set(g.get("id"), v)
        elif t == "VOICE_STATE_UPDATE":
            self._set(d.get("guild_id"), d)

    def _set(self, guild, v):
        if self.me is None or v.get("user_id") != self.me:
            return
        if v.get("channel_id"):
            self.channels[guild] = v["channel_id"]
        else:
            self.channels.pop(guild, None)
__EOF__
cat > test_state.py <<'__EOF__'
from state import VoiceState

s = VoiceState()
s.handle({"t": "READY", "d": {"user": {"id": "me"}, "guilds": []}})
update = lambda u, g, c: s.handle({"t": "VOICE_STATE_UPDATE", "d": {"user_id": u, "guild_id": g, "channel_id": c}})
update("other", None, "x")
assert not s.channels
update("me", "g", "c")
update("me", None, "dm")
update("me", "g", None)
assert s.channels == {None: "dm"}   # still in a call: stay out
update("me", None, None)
assert not s.channels               # call over: rejoin
print("ok")
__EOF__
cat > main.py <<'__EOF__'
import json
import os
import time
import zlib

import zstandard
from playwright.sync_api import sync_playwright

from state import VoiceState

GUILD, CHANNEL = os.environ["GUILD_ID"], os.environ["CHANNEL_ID"]
SHOW_URL = os.environ.get("SHOW_URL")
REJOIN_DELAY = 10  # seconds out of all voice before joining; covers device handover

state = VoiceState()
free_since = None


def watch(ws):
    """Read the client's own gateway traffic (passive, nothing is sent)."""
    if "gateway" not in ws.url or "discord.gg" not in ws.url:
        return
    if "zstd-stream" in ws.url:
        inflate = zstandard.ZstdDecompressor().decompressobj()
    elif "zlib-stream" in ws.url:
        inflate = zlib.decompressobj()
    else:
        inflate = None
    buf = bytearray()

    def frame(data):
        try:
            if isinstance(data, bytes):
                buf.extend(inflate.decompress(data))
                data = buf.decode()
            msg = json.loads(data)
            buf.clear()
            state.handle(msg)
        except (UnicodeDecodeError, json.JSONDecodeError):
            pass  # partial message, wait for the next frame

    ws.on("framereceived", frame)


with sync_playwright() as p:
    ctx = p.chromium.launch_persistent_context(
        "/data/profile",
        headless=False,
        no_viewport=True,
        locale="en-US",
        permissions=["microphone"],
        args=[
            "--start-maximized",
            "--auto-select-desktop-capture-source=Entire screen",
            "--disable-background-timer-throttling",
            "--disable-renderer-backgrounding",
        ],
    )
    page = ctx.pages[0] if ctx.pages else ctx.new_page()
    page.on("websocket", watch)
    page.goto(f"https://discord.com/channels/{GUILD}/{CHANNEL}")
    show = None
    print("Log in through noVNC if asked.")

    while True:
        page.wait_for_timeout(3000)  # also lets websocket events run
        if state.me is None:
            continue
        try:
            if state.channels:
                free_since = None
            else:
                free_since = free_since or time.time()
                if time.time() - free_since >= REJOIN_DELAY:
                    print("joining")
                    page.bring_to_front()
                    link = page.locator(f'[data-list-item-id="channels___{CHANNEL}"]')
                    if not link.count():
                        page.goto(f"https://discord.com/channels/{GUILD}/{CHANNEL}")
                    link.click(timeout=15000)
                    free_since = None
                    continue

            if state.channels.get(GUILD) == CHANNEL:
                share = page.get_by_role("button", name="Share Your Screen").first
                if share.is_visible():
                    print("starting stream")
                    page.bring_to_front()
                    share.click()
                    page.wait_for_timeout(3000)
                    if SHOW_URL:
                        show = show or ctx.new_page()
                        if show.url != SHOW_URL:
                            show.goto(SHOW_URL)
                        show.bring_to_front()
        except Exception as e:
            print("retrying:", e)
__EOF__
}

install_app() {
  apt-get update
  apt-get install -y curl ca-certificates
  command -v docker >/dev/null || curl -fsSL https://get.docker.com | sh
  mkdir -p /opt/discord-streamer
  cd /opt/discord-streamer
  write_files
  printf "GUILD_ID='%s'\nCHANNEL_ID='%s'\nVNC_PASSWORD='%s'\nSHOW_URL='%s'\n" \
    "$GUILD_ID" "$CHANNEL_ID" "$VNC_PASSWORD" "$SHOW_URL" > .env
  chmod 600 .env
  docker compose up -d --build
  echo
  echo "Done. Log in at http://$(hostname -I | awk '{print $1}'):6080/vnc.html"
}

ask() { read -rp "$2: " "$1" </dev/tty; }

main() {
  [ "$(id -u)" = 0 ] || { echo "Run as root"; exit 1; }
  ask GUILD_ID "Server ID"
  ask CHANNEL_ID "Voice channel ID"
  ask VNC_PASSWORD "VNC password (max 8 chars)"
  ask SHOW_URL "Web page to stream (Enter to skip)"
  [[ $GUILD_ID =~ ^[0-9]+$ && $CHANNEL_ID =~ ^[0-9]+$ ]] || { echo "IDs must be numbers"; exit 1; }
  [[ -n $VNC_PASSWORD && "$VNC_PASSWORD$SHOW_URL" != *\'* ]] || { echo "Password required, no ' characters"; exit 1; }
  export GUILD_ID CHANNEL_ID VNC_PASSWORD SHOW_URL

  if ! command -v pct >/dev/null; then install_app; return; fi

  local id template storage=${STORAGE:-local-lvm}
  id=$(pvesh get /cluster/nextid)
  pveam update
  template=$(pveam available --section system | awk '/debian-12-standard/ {print $2}' | sort -V | tail -n1)
  pveam download local "$template"
  pct create "$id" "local:vztmpl/$template" --hostname discord-streamer \
    --unprivileged 1 --features nesting=1,keyctl=1 --cores 2 --memory 3072 \
    --rootfs "$storage:16" --net0 name=eth0,bridge=vmbr0,ip=dhcp --onboot 1
  pct start "$id"
  for _ in $(seq 30); do pct exec "$id" -- getent hosts deb.debian.org >/dev/null && break; sleep 2; done
  pct exec "$id" -- env GUILD_ID="$GUILD_ID" CHANNEL_ID="$CHANNEL_ID" \
    VNC_PASSWORD="$VNC_PASSWORD" SHOW_URL="$SHOW_URL" \
    bash -c "set -euo pipefail; $(declare -f write_files install_app); install_app"
  echo "Container ID: $id"
}

main
