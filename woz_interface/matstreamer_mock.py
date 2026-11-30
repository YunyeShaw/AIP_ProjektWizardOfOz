#!/usr/bin/env python3
"""Fake mat_streamer for testing the WoZ GUI without the school MATLAB runtime or Unreal.

Imitates the interface described in the Mat Streamer documentation (api-detail):
  UDP  :9001  OSC commands as plain comma-separated text, e.g. "/play,Taro,body,nod,0,0,0"
              /play /stop /pause /resume /seek /loop /quit  (others are logged and ignored)
  HTTP :9090  GET /state, /playback, /logs?since=<ms>   (JSON, same shape as the docs)

Playback only simulates timing: a session ends after the asset duration (or loops).
Usage: python3 matstreamer_mock.py [osc_port] [http_port]     (defaults 9001 9090)
"""
import json, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

OSC_PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 9001
HTTP_PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 9090

CHARACTERS = [{"name": "Taro", "facePort": 7001, "bodyPort": 7002, "index": 1}]
# file_id -> (kind, duration seconds). Edit to match the real data/face and data/body files.
ASSETS = {
    "Face": ("face", 3.64), "Talk": ("face", 2.0),
    "nod": ("body", 1.5), "shake_head": ("body", 1.8), "smile": ("body", 2.0), "listen": ("body", 3.0),
    "think": ("body", 2.5), "point_menu": ("body", 2.5), "wave": ("body", 2.0),
}
FPS = 60

lock = threading.Lock()
sessions = {}      # (char_lower, channel) -> dict
logs = []
paused = False


def log(level, module, message):
    entry = {"timestamp": int(time.time() * 1000), "level": level, "module": module, "message": message}
    with lock:
        logs.append(entry)
        del logs[:-500]
    print(f"[mat_streamer mock] {level} {module}: {message}", flush=True)


def find_char(name):
    for c in CHARACTERS:
        if c["name"].lower() == name.lower():
            return c
    return None


def cmd_play(a):
    if len(a) < 3:
        return log("WARN", "CommandServer", "play needs character,channel,file_id")
    char, ch, fid = a[0], a[1].lower(), a[2]
    t0 = float(a[3]) if len(a) > 3 and a[3] else 0.0
    dur = float(a[4]) if len(a) > 4 and a[4] else 0.0
    loop = len(a) > 5 and a[5].strip() in ("1", "true")
    if not find_char(char):
        return log("WARN", "PlaybackManager", f"unknown character {char}")
    asset = ASSETS.get(fid)
    if not asset or asset[0] != ch:
        return log("WARN", "PlaybackManager", f"asset {fid} not registered for channel {ch}")
    total = asset[1]
    length = (dur if dur > 0 else total - t0)
    with lock:
        sessions[(char.lower(), ch)] = {"character": char, "channel": ch, "file_id": fid,
                                        "start": time.time(), "length": max(length, 0.01),
                                        "loop": loop, "paused_at": None}
    log("INFO", "PlaybackManager", f"Started session: {char}/{ch} -> {fid} ({int(length * FPS)} frames)"
        + (" loop" if loop else ""))


def cmd_stop(a):
    with lock:
        keys = [k for k in sessions
                if (not a or a[0].lower() == k[0]) and (len(a) < 2 or a[1].lower() == k[1])]
        for k in keys:
            del sessions[k]
    log("INFO", "PlaybackManager", f"Stopped {len(keys)} session(s) {','.join(a)}")


def cmd_pause(_a):
    global paused
    now = time.time()
    with lock:
        for s in sessions.values():
            s["paused_at"] = now
    log("INFO", "PlaybackManager", "Paused")


def cmd_resume(_a):
    now = time.time()
    with lock:
        for s in sessions.values():
            if s["paused_at"] is not None:
                s["start"] += now - s["paused_at"]
                s["paused_at"] = None
    log("INFO", "PlaybackManager", "Resumed")


def cmd_loop(a):
    if not a:
        return
    flag = a[0].strip() == "1"
    with lock:
        for k, s in sessions.items():
            if (len(a) < 2 or a[1].lower() == k[0]) and (len(a) < 3 or a[2].lower() == k[1]):
                s["loop"] = flag
    log("INFO", "PlaybackManager", f"loop={flag}")


COMMANDS = {"/play": cmd_play, "/stop": cmd_stop, "/pause": cmd_pause, "/resume": cmd_resume, "/loop": cmd_loop}


def handle_datagram(data):
    text = data.decode("ascii", errors="replace").strip("\x00 \r\n")
    if not text.startswith("/"):
        return log("WARN", "CommandServer", f"binary/unknown datagram ({len(data)} bytes)")
    parts = [p.strip() for p in text.split(",")]
    fn = COMMANDS.get(parts[0].lower())
    log("DEBUG", "CommandServer", f"<- {text}")
    if fn:
        try:
            fn(parts[1:])
        except Exception as e:  # keep the mock alive on bad input
            log("ERROR", "CommandServer", f"{text}: {e}")
    else:
        log("WARN", "CommandServer", f"command not implemented in mock: {parts[0]}")


def osc_loop():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", OSC_PORT))
    print(f"[mat_streamer mock] OSC (UDP) on 127.0.0.1:{OSC_PORT}", flush=True)
    while True:
        data, _ = sock.recvfrom(65535)
        handle_datagram(data)


def playback_snapshot():
    now = time.time()
    out = []
    with lock:
        for k in list(sessions):
            s = sessions[k]
            ref = s["paused_at"] if s["paused_at"] is not None else now
            el = ref - s["start"]
            if el >= s["length"] and not s["loop"]:
                del sessions[k]
                continue
            if s["loop"]:
                el %= s["length"]
            out.append({"character": s["character"], "channel": s["channel"], "file_id": s["file_id"],
                        "frame_idx": int(el * FPS), "max_frame": int(s["length"] * FPS),
                        "active": True, "paused": s["paused_at"] is not None, "loop": s["loop"]})
    return {"sessions": out}


class Http(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        u = urlparse(self.path)
        if u.path == "/state":
            body = {"characters": CHARACTERS,
                    "assets": [{"file_id": f, "kind": k, "duration": d, "description": "", "tags": [], "loop": False}
                               for f, (k, d) in ASSETS.items()],
                    "oscConnected": True, "preloadComplete": True, "preloadTotal": len(ASSETS),
                    "preloadReady": len(ASSETS), "preloadFailed": 0, "preloadFailures": []}
        elif u.path == "/playback":
            body = playback_snapshot()
        elif u.path == "/logs":
            since = int(parse_qs(u.query).get("since", ["0"])[0])
            with lock:
                body = {"logs": [e for e in logs if e["timestamp"] > since]}
        else:
            self.send_error(404)
            return
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main():
    threading.Thread(target=osc_loop, daemon=True).start()
    srv = ThreadingHTTPServer(("127.0.0.1", HTTP_PORT), Http)
    print(f"[mat_streamer mock] HTTP on 127.0.0.1:{HTTP_PORT}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
