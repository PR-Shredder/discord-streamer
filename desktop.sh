#!/bin/bash
# Run inside the discord-streamer container. Switch back: see the end of this file.
set -euo pipefail
mkdir -p /opt/discord-desktop && cd /opt/discord-desktop
cp /opt/discord-streamer/.env .
echo data > .dockerignore
cat > Dockerfile <<'__EOF__'
FROM mcr.microsoft.com/playwright/python:v1.55.0-noble
RUN apt-get update && apt-get install -y --no-install-recommends x11vnc novnc websockify xvfb curl dbus-x11 xdotool \
 && curl -fsSL -o /tmp/discord.deb "https://discord.com/api/download?platform=linux&format=deb" \
 && apt-get install -y /tmp/discord.deb && rm -rf /tmp/discord.deb /var/lib/apt/lists/*
RUN pip install --no-cache-dir playwright==1.55.0 zstandard
WORKDIR /app
COPY . .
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
export HOME=/data/home; mkdir -p $HOME
rm -f /tmp/.X99-lock /data/pages/Singleton* $HOME/.config/discord/Singleton*
Xvfb :99 -screen 0 1920x1080x24 &
sleep 2
x11vnc -display :99 -forever -shared -passwd "$VNC_PASSWORD" -quiet &
websockify --web /usr/share/novnc 6080 localhost:5900 &
exec dbus-run-session -- python -u main.py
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
cat > etf.py <<'__EOF__'
"""Just enough Erlang term format to read the desktop client's gateway."""
import struct


def decode(data):
    if data[0] != 131:
        raise ValueError("not ETF")
    value, end = _term(data, 1)
    if end != len(data):
        raise ValueError("incomplete")
    return value


def _num(d, i, n):
    if i + n > len(d):
        raise ValueError("incomplete")
    return int.from_bytes(d[i:i + n], "big"), i + n


def _take(d, i, size_len):
    n, i = _num(d, i, size_len)
    if i + n > len(d):
        raise ValueError("incomplete")
    return bytes(d[i:i + n]), i + n


def _many(d, i, n):
    out = []
    for _ in range(n):
        v, i = _term(d, i)
        out.append(v)
    return out, i


def _term(d, i):
    tag, i = d[i], i + 1
    if tag == 97:
        return _num(d, i, 1)
    if tag == 98:
        return struct.unpack_from(">i", d, i)[0], i + 4
    if tag == 70:
        return struct.unpack_from(">d", d, i)[0], i + 8
    if tag in (110, 111):  # big ints are Discord IDs: return as text
        n, i = _num(d, i, 1 if tag == 110 else 4)
        sign, raw = d[i], d[i + 1:i + 1 + n]
        v = int.from_bytes(raw, "little")
        return str(-v if sign else v), i + 1 + n
    if tag in (100, 118, 115, 119):
        raw, i = _take(d, i, 2 if tag in (100, 118) else 1)
        name = raw.decode()
        return {"nil": None, "null": None, "true": True, "false": False}.get(name, name), i
    if tag == 109:
        raw, i = _take(d, i, 4)
        return raw.decode("utf-8", "replace"), i
    if tag == 107:
        raw, i = _take(d, i, 2)
        return list(raw), i
    if tag == 106:
        return [], i
    if tag == 108:
        n, i = _num(d, i, 4)
        out, i = _many(d, i, n)
        _, i = _term(d, i)  # tail
        return out, i
    if tag == 104:
        n, i = _num(d, i, 1)
        return _many(d, i, n)
    if tag == 116:
        n, i = _num(d, i, 4)
        flat, i = _many(d, i, n * 2)
        return dict(zip(flat[::2], flat[1::2])), i
    raise ValueError(f"tag {tag}")
__EOF__
cat > main.py <<'__EOF__'
import os
import re
import struct
import subprocess
import time
import zlib

import zstandard
from playwright.sync_api import sync_playwright

import etf
from state import VoiceState

GUILD, CHANNEL = os.environ["GUILD_ID"], os.environ["CHANNEL_ID"]
PAGES = os.environ.get("SHOW_URL", "").split()
state = VoiceState()


def watch(ws):
    """Read the client's own gateway traffic (passive)."""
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
        if not isinstance(data, bytes):
            return
        buf.extend(inflate.decompress(data) if inflate else data)
        try:
            msg = etf.decode(buf)
        except (ValueError, IndexError, struct.error):
            return  # partial message
        buf.clear()
        state.handle(msg)

    ws.on("framereceived", frame)


def click_if_there(locator):
    if locator.count() and locator.first.is_visible():
        locator.first.click(timeout=5000)
        return True
    return False


subprocess.Popen(["/usr/share/discord/Discord" if os.path.exists("/usr/share/discord/Discord") else "discord",
                  "--no-sandbox", "--remote-debugging-port=9222"])

with sync_playwright() as p:
    page = None
    while page is None:
        time.sleep(5)
        try:
            app = p.chromium.connect_over_cdp("http://127.0.0.1:9222")
            page = next((x for c in app.contexts for x in c.pages if "discord.com" in x.url), None)
        except Exception as e:
            print("waiting for Discord:", e)
    page.on("websocket", watch)
    page.reload()  # new gateway connection, so we see it from the start
    print("Log in through noVNC if asked.")

    free_since = show = None
    turn, switched = 0, time.time()
    while True:
        page.wait_for_timeout(3000)
        if state.me is None:
            continue
        try:
            if state.channels:
                free_since = None
            else:
                free_since = free_since or time.time()
                if time.time() - free_since >= 10:
                    print("joining")
                    link = page.locator(f'[data-list-item-id="channels___{CHANNEL}"]')
                    if not link.count():
                        page.goto(f"https://discord.com/channels/{GUILD}/{CHANNEL}")
                    link.click(timeout=15000)
                    free_since = None
                    continue

            if show and len(PAGES) > 1 and time.time() - switched >= 300:
                turn, switched = turn + 1, time.time()
                show.goto(PAGES[turn % len(PAGES)])

            if show and len(PAGES) == 1 and time.time() - switched >= 60:
                turn, switched = turn + 1, time.time()
                show.get_by_text(("Home", "Crypto")[turn % 2], exact=True).filter(visible=True).first.click(timeout=5000)

            if page.locator('[role="dialog"]').count():
                page.keyboard.press("Escape")
                page.wait_for_timeout(1000)
            share = page.get_by_role("button", name=re.compile("^Share (Your )?Screen$"))
            if state.channels.get(GUILD) == CHANNEL and click_if_there(share):
                print("starting stream")
                page.wait_for_timeout(2000)
                click_if_there(page.get_by_role("tab", name=re.compile("Screen")))
                page.wait_for_timeout(4000)
                label = page.get_by_text(re.compile(r"^(Screen 1|Entire [Ss]creen)$")).last  # .first is the tab
                box = label.bounding_box(timeout=5000)
                print("preview label at", box)
                page.mouse.click(box["x"] + 60, box["y"] - 100)  # the preview above the label
                click_if_there(page.get_by_role("button", name="Go Live"))
                page.wait_for_timeout(3000)
                if PAGES and not show and page.get_by_role("button", name=re.compile("Stop (Streaming|Sharing)")).count():
                    subprocess.run("xdotool search --onlyvisible --class discord windowsize %@ 960 1080 windowmove %@ 0 0", shell=True)
                    ctx = p.chromium.launch_persistent_context(
                        "/data/pages", headless=False, no_viewport=True, ignore_default_args=["--enable-automation"],
                        args=["--window-position=960,0", "--window-size=960,1080", "--hide-crash-restore-bubble"])
                    show = ctx.pages[0]
                    show.goto(PAGES[turn % len(PAGES)])
        except Exception as e:
            print("retrying:", e)
__EOF__
docker compose build
(cd /opt/discord-streamer && docker compose down)
docker compose up -d
echo "Done. Log in again through noVNC (same link)."
# Back to the web version:
# cd /opt/discord-desktop && docker compose down && cd /opt/discord-streamer && docker compose up -d
