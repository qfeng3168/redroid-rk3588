#!/usr/bin/env python3
"""container_api: VMOS Edge client compatibility layer for redroid (A13 / RK3588).

Replaces the retired cvd-bridge, which fronted Cuttlefish A17 (that container
was removed on 2026-12-06, so 18182 had been serving a dead instance ever
since). Same wire contract, new backend: the G98 box's redroid instance pool.

Instance pool -- identical discovery to console/console.py, so the two
control planes can never disagree about what exists:

  /vol1/redroid-inst/vm<N>/   managed by mgr.sh  (index >= 2, adb 5555+N)
  redroid / redroid2          legacy hand-built containers (adb 5555 / 5556)

Endpoints (unchanged from cvd-bridge, so vmos-edge-desktop needs no patch):

  POST /v1/heartbeat
  POST /v1/systeminfo
  POST /container_api/v1/get_db                 -> {list: [device]}
  POST /container_api/v1/run        {db_id}     -> mgr.sh start / docker start
  POST /container_api/v1/stop       {db_id}
  POST /container_api/v1/reboot     {db_id}
  POST /container_api/v1/screenshots[?raw=1][?db_id=]
  POST /container_api/v1/input      {db_id, action, ...}
  POST /container_api/v1/get_android_detail {db_id}
  GET  /container_api/v1/screenshots
  GET  /stream[?db_id=]                         browser viewer (jmuxer)
  GET  /ws/stream[?db_id=]                      H.264 over WebSocket

Stdlib only. Every instance field reported to the client is read from the
guest at request time (cached ~4s), so the desktop shows the real resolution
rather than a hardcoded 1920x1080 -- the old bridge hardcoded it, and the
guest had been overridden to 1280x800, which silently skewed touch mapping.

Env:
  BRIDGE_PORT         default 18182 (matches the client's DEFAULT_PORT)
  BRIDGE_TOKEN        optional; required as X-Bridge-Token / ?token=
  REDROID_INST_ROOT   default /vol1/redroid-inst
  CONTAINER_API_ADB   default /srv/console/adb (same binary console.py uses;
                      a mismatched adb version would kill the shared server)
  CONTAINER_API_MGR   default $REDROID_INST_ROOT/mgr.sh
"""
import base64
import hashlib
import json
import os
import re
import struct
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
HERE = os.path.dirname(os.path.abspath(__file__))

PORT = int(os.environ.get("BRIDGE_PORT", "18182"))
TOKEN = os.environ.get("BRIDGE_TOKEN", "")
ROOT = os.environ.get("REDROID_INST_ROOT", "/vol1/redroid-inst")
ADB = os.environ.get("CONTAINER_API_ADB", "/srv/console/adb")
MGR = os.environ.get("CONTAINER_API_MGR", os.path.join(ROOT, "mgr.sh"))

# Legacy hand-built instances: streamable and start/stoppable, but their
# compose files live outside ROOT so mgr.sh does not own them.
LEGACY = {"redroid": 5555, "redroid2": 5556}

CACHE_TTL = 4.0
_cache = {}
_cache_lock = threading.Lock()


# ------------------------------------------------------------------ helpers
def sh(args, timeout=30):
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    except (subprocess.TimeoutExpired, OSError) as e:
        return subprocess.CompletedProcess(args, 1, "", str(e))


def sh_bin(args, timeout=30):
    try:
        return subprocess.run(args, capture_output=True, timeout=timeout)
    except (subprocess.TimeoutExpired, OSError) as e:
        return subprocess.CompletedProcess(args, 1, b"", str(e).encode())


def serial_of(port):
    return "127.0.0.1:%d" % port


def adb(port, shell_cmd, timeout=20):
    return sh([ADB, "-s", serial_of(port), "shell", shell_cmd], timeout=timeout)


def adb_bin(port, args, timeout=30):
    return sh_bin([ADB, "-s", serial_of(port)] + args, timeout=timeout)


def adb_ensure(port, timeout=10):
    """(Re)connect the transport if adb lost it after a container restart."""
    r = sh([ADB, "devices"], timeout=timeout)
    if serial_of(port) in r.stdout:
        return
    sh([ADB, "connect", serial_of(port)], timeout=timeout)


def guest_prop(port, name, timeout=10):
    r = adb(port, "getprop " + name, timeout=timeout)
    return r.stdout.strip() if r.returncode == 0 else ""


def guest_size(port):
    """Return (w, h) actually in effect. wm size reports both the panel and
    any override; the override is what the compositor and touch digitiser
    use, so it wins."""
    r = adb(port, "wm size", timeout=10)
    if r.returncode != 0:
        return (0, 0)
    w = h = 0
    for line in r.stdout.splitlines():
        m = re.search(r"(?:Override|Physical) size:\s*(\d+)x(\d+)", line)
        if not m:
            continue
        if "Override" in line:
            return (int(m.group(1)), int(m.group(2)))
        if not w:
            w, h = int(m.group(1)), int(m.group(2))
    return (w, h)


def docker_states():
    r = sh(["docker", "ps", "-a", "--format", "{{.Names}}\t{{.State}}\t{{.Image}}"], 15)
    out = {}
    for line in r.stdout.splitlines():
        p = line.split("\t")
        if len(p) >= 2:
            out[p[0]] = {"state": p[1], "image": p[2] if len(p) > 2 else ""}
    return out


def read_env(path):
    vals = {}
    try:
        with open(path) as f:
            for line in f:
                if "=" in line and not line.strip().startswith("#"):
                    k, v = line.strip().split("=", 1)
                    vals[k.strip()] = v.strip()
    except OSError:
        pass
    return vals


def list_instances():
    """Every instance the pool knows about, with its adb port and docker state."""
    states = docker_states()
    out = []
    try:
        names = sorted(os.listdir(ROOT))
    except OSError:
        names = []
    for name in names:
        d = os.path.join(ROOT, name)
        if name == "template" or not os.path.isdir(d):
            continue
        envf = os.path.join(d, "instance.env")
        if not os.path.isfile(envf):
            continue
        env = read_env(envf)
        port = int(env.get("PORT") or 0)
        if not port:
            m = re.match(r"vm(\d+)$", name)
            port = 5555 + int(m.group(1)) if m else 0
        out.append({
            "name": name,
            "port": port,
            "managed": True,
            "width": int(env.get("WIDTH") or 0),
            "height": int(env.get("HEIGHT") or 0),
            "fps": int(env.get("FPS") or 0),
            "index": int(env.get("INDEX") or 0),
            "docker": states.get(name, {}).get("state", "absent"),
            "image": states.get(name, {}).get("image", ""),
        })
    for name, port in sorted(LEGACY.items()):
        out.append({
            "name": name,
            "port": port,
            "managed": False,
            "width": 0,
            "height": 0,
            "fps": 0,
            "index": 0,
            "docker": states.get(name, {}).get("state", "absent"),
            "image": states.get(name, {}).get("image", ""),
        })
    return out


def find_instance(db_id):
    insts = list_instances()
    if db_id:
        for it in insts:
            if it["name"] == db_id:
                return it
        return None
    for it in insts:
        if it["docker"] == "running":
            return it
    return insts[0] if insts else None


def instance_state(inst):
    if not inst:
        return "absent"
    if inst["docker"] != "running":
        return "stopped"
    adb_ensure(inst["port"])
    b = guest_prop(inst["port"], "sys.boot_completed", timeout=8)
    if b == "1":
        return "running"
    return "starting" if b else "stopped"


def device_obj(inst):
    """Client-facing shape. Guest facts are cached briefly: get_db is polled
    by the desktop every second or so, and each field costs an adb round trip."""
    if not inst:
        return None
    key = inst["name"]
    now = time.time()
    with _cache_lock:
        hit = _cache.get(key)
        if hit and now - hit[0] < CACHE_TTL:
            return hit[1]

    state = instance_state(inst)
    w, h, fps = inst["width"], inst["height"], inst["fps"]
    release = model = ""
    mem_mb = 0
    cpus = 0
    if state in ("running", "starting"):
        release = guest_prop(inst["port"], "ro.build.version.release") or "13"
        model = guest_prop(inst["port"], "ro.product.model") or "redroid"
        gw, gh = guest_size(inst["port"])
        if gw and gh:
            w, h = gw, gh
        r = adb(inst["port"], "cat /proc/meminfo", timeout=10)
        m = re.search(r"MemTotal:\s*(\d+) kB", r.stdout or "")
        if m:
            mem_mb = int(m.group(1)) // 1024
        r = adb(inst["port"], "nproc", timeout=8)
        cpus = int(r.stdout.strip()) if r.stdout.strip().isdigit() else 0

    obj = {
        "db_id": inst["name"],
        "user_name": model or ("redroid A13 (%s)" % inst["name"]),
        "state": state,
        "adb": inst["port"],
        "aosp_version": release or "13",
        "width": str(w or 1920),
        "height": str(h or 1080),
        "fps": str(fps or 60),
        "memory": mem_mb,
        "cpus": cpus,
        "image": inst["image"] or "redroid-a13:g98",
        "device_type": "redroid",
        "ip": "127.0.0.1",
        "managed": inst["managed"],
    }
    with _cache_lock:
        _cache[key] = (now, obj)
    return obj


def stream_size(w, h):
    """Encoder size, derived from the guest's real aspect ratio.

    Two hard constraints learned on this box:
      - a fixed 960x540 stretches non-16:9 content (the pool runs everything
        from 1280x800 TV boxes to 1440x3088 phones);
      - scaling by width alone blows up portrait panels -- 1440x3088 at
        width 960 becomes 960x2059, which screenrecord rejects outright
        (it emits an empty stream). Cap the long edge instead.
    """
    try:
        w, h = int(w), int(h)
    except (TypeError, ValueError):
        return "960x540"
    if w <= 0 or h <= 0:
        return "960x540"
    long_edge, short_edge = max(w, h), min(w, h)
    scale = min(1.0, 1280.0 / long_edge, 720.0 / short_edge)
    sw = max(2, int(round(w * scale / 2.0)) * 2)
    sh = max(2, int(round(h * scale / 2.0)) * 2)
    return "%dx%d" % (sw, sh)


def lifecycle(inst, action):
    """start / stop / restart. Managed instances go through mgr.sh because it
    owns the loop-mount of data.img; legacy ones are plain docker."""
    if not inst:
        return 1, "no such instance"
    name = inst["name"]
    if inst["managed"]:
        r = sh([MGR, action, name], timeout=300 if action != "stop" else 120)
    else:
        cmd = {"start": ["docker", "start", name],
               "stop": ["docker", "stop", "-t", "10", name],
               "restart": ["docker", "restart", "-t", "10", name]}[action]
        r = sh(cmd, timeout=300 if action != "stop" else 120)
    with _cache_lock:
        _cache.pop(name, None)
    out = ((r.stdout or "") + (r.stderr or "")).strip()
    return r.returncode, out[-2000:]


# ------------------------------------------------------------------- server
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    # -- plumbing
    def _send(self, code, ctype, payload):
        if isinstance(payload, str):
            payload = payload.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def _json(self, obj, code=200):
        self._send(code, "application/json", json.dumps(obj))

    def _ok(self, data=None):
        self._json({"code": 200, "msg": "success",
                    "data": data if data is not None else {}})

    def _serve_file(self, name, ctype):
        try:
            with open(os.path.join(HERE, name), "rb") as f:
                self._send(200, ctype, f.read())
        except OSError:
            self._json({"code": 404, "msg": "missing " + name}, 404)

    def _query(self):
        if "?" not in self.path:
            return {}
        q = {}
        for kv in self.path.split("?", 1)[1].split("&"):
            if "=" in kv:
                k, v = kv.split("=", 1)
                q[k] = v
        return q

    def _authorized(self):
        if not TOKEN:
            return True
        if self.headers.get("X-Bridge-Token") == TOKEN:
            return True
        return self._query().get("token") == TOKEN

    def _path(self):
        return self.path.split("?")[0]

    # -- GET
    def do_GET(self):
        path = self._path()
        if not self._authorized():
            return self._json({"code": 401, "msg": "bad token"}, 401)
        if path.startswith("/container_api/v1/screenshots"):
            return self._screenshot(self._query().get("db_id"))
        if path == "/ws/stream":
            return self._ws_stream(self._query().get("db_id"))
        if path in ("/stream", "/", "/index.html"):
            return self._serve_file("stream.html", "text/html; charset=utf-8")
        if path == "/jmuxer.min.js":
            return self._serve_file("jmuxer.min.js", "application/javascript")
        return self._json({"code": 404, "msg": "not found"}, 404)

    def _screenshot(self, db_id):
        inst = find_instance(db_id)
        if not inst:
            return self._json({"code": 404, "msg": "no such instance"}, 404)
        if instance_state(inst) != "running":
            return self._json({"code": 409, "msg": "instance not running"}, 409)
        adb_ensure(inst["port"])
        r = adb_bin(inst["port"], ["exec-out", "screencap", "-p"], timeout=30)
        png = r.stdout
        if r.returncode != 0 or not png.startswith(b"\x89PNG"):
            return self._json({"code": 500, "msg": "screencap failed"}, 500)
        self._send(200, "image/png", png)

    # -- WebSocket H.264 pump (screenrecord -> JMuxer page)
    def _ws_send(self, payload, opcode=0x2):
        head = b"\x82" if opcode == 0x2 else b"\x81"
        n = len(payload)
        if n < 126:
            head += bytes([n])
        elif n < 65536:
            head += b"\x7e" + struct.pack(">H", n)
        else:
            head += b"\x7f" + struct.pack(">Q", n)
        self.wfile.write(head + payload)

    def _ws_stream(self, db_id):
        key = self.headers.get("Sec-WebSocket-Key", "")
        if not key:
            return self._json({"code": 400, "msg": "no ws key"}, 400)
        inst = find_instance(db_id)
        if not inst or instance_state(inst) != "running":
            return self._json({"code": 409, "msg": "instance not running"}, 409)

        accept = base64.b64encode(
            hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
        self.send_response(101, "Switching Protocols")
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", accept)
        self.end_headers()

        obj = device_obj(inst) or {}
        size = stream_size(obj.get("width"), obj.get("height"))
        cmd = [ADB, "-s", serial_of(inst["port"]), "exec-out", "screenrecord",
               "--output-format=h264", "--size", size,
               "--bit-rate", "4000000", "-"]
        strikes = 0
        try:
            while strikes < 3:
                adb_ensure(inst["port"])
                started = time.time()
                proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                        stderr=subprocess.DEVNULL)
                sent = 0
                try:
                    while True:
                        # read1(), not read(): read(65536) blocks until the
                        # full 64 KiB is buffered, which on a near-static
                        # screen means the viewer sees nothing for seconds.
                        # read1 returns as soon as any bytes land.
                        chunk = proc.stdout.read1(65536)
                        if not chunk:
                            break
                        self._ws_send(chunk)
                        sent += len(chunk)
                finally:
                    proc.kill()
                    proc.wait()
                # screenrecord caps at 180s: tell the viewer to reset its muxer
                if sent == 0 and time.time() - started < 2:
                    strikes += 1
                else:
                    strikes = 0
                self._ws_send(json.dumps({"type": "restart"}).encode(), opcode=0x1)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    # -- POST
    def do_POST(self):
        if not self._authorized():
            return self._json({"code": 401, "msg": "bad token"}, 401)
        path = self._path()
        body = {}
        try:
            n = int(self.headers.get("Content-Length") or 0)
            if n:
                body = json.loads(self.rfile.read(n) or b"{}")
        except Exception:
            body = {}
        db_id = body.get("db_id") or self._query().get("db_id")
        try:
            if path == "/v1/heartbeat":
                return self._ok({"ts": int(time.time())})

            if path == "/v1/systeminfo":
                r = sh(["uname", "-sr"], 10)
                mem = 0
                try:
                    with open("/proc/meminfo") as f:
                        mem = int(f.readline().split()[1]) // 1024
                except (OSError, ValueError, IndexError):
                    pass
                return self._ok({"os": r.stdout.strip(),
                                 "mem_total_mb": mem,
                                 "device": "G98 RK3588"})

            if path == "/container_api/v1/get_db":
                objs = [device_obj(i) for i in list_instances()]
                return self._json({"code": 200, "msg": "success",
                                   "data": {"list": [o for o in objs if o]}})

            if path == "/container_api/v1/run":
                inst = find_instance(db_id)
                rc, out = lifecycle(inst, "start")
                st = instance_state(find_instance(inst["name"] if inst else None))
                if rc != 0 and st != "running":
                    return self._json({"code": 500, "msg": out}, 500)
                return self._ok({"state": st, "log": out})

            if path == "/container_api/v1/stop":
                inst = find_instance(db_id)
                rc, out = lifecycle(inst, "stop")
                return self._ok({"state": "stopped", "rc": rc, "log": out})

            if path == "/container_api/v1/reboot":
                inst = find_instance(db_id)
                rc, out = lifecycle(inst, "restart")
                st = instance_state(find_instance(inst["name"] if inst else None))
                return self._ok({"state": st, "rc": rc, "log": out})

            if path.startswith("/container_api/v1/screenshots"):
                return self._screenshot(db_id)

            if path == "/container_api/v1/input":
                return self._input(db_id, body)

            if path == "/container_api/v1/get_android_detail":
                inst = find_instance(db_id)
                if not inst:
                    return self._json({"code": 404, "msg": "no such instance"}, 404)
                if instance_state(inst) != "running":
                    return self._json({"code": 409, "msg": "instance not running"}, 409)
                detail = {}
                for k in ("ro.build.version.release", "ro.build.version.sdk",
                          "ro.build.fingerprint", "ro.product.model",
                          "ro.product.brand", "ro.product.device",
                          "ro.serialno", "ro.build.type"):
                    detail[k] = guest_prop(inst["port"], k)
                gw, gh = guest_size(inst["port"])
                detail["screen"] = "%dx%d" % (gw, gh)
                detail["adb_port"] = inst["port"]
                detail["db_id"] = inst["name"]

                # ---- simulated device identity (from L4 persist props) ----
                # The AT modem (l4-modemd) answers IMEI/IMSI/MSISDN/ICCID over
                # +CGSN/+CIMI/+CNUM/+CCID. The same values live in persist.l4.*
                # so the control plane can report the exact identity the guest
                # telephony stack sees. profile=esim switches the active set.
                profile = guest_prop(inst["port"], "persist.l4.modem.profile") or "sim"
                pfx = "persist.l4.esim." if profile == "esim" else "persist.l4.modem."
                ident = {}
                for label, key in (("imei", "imei"), ("imsi", "imsi"),
                                   ("phone_number", "msisdn"), ("iccid", "iccid"),
                                   ("operator", "op_long")):
                    v = guest_prop(inst["port"], pfx + key)
                    if not v and key == "imei":       # esim profile may lack imei
                        v = guest_prop(inst["port"], "persist.l4.modem.imei")
                    if v:
                        ident[label] = v
                if ident:
                    ident["profile"] = profile
                    detail["sim"] = ident
                # WiFi / Bluetooth are属性层模拟 (see op-sim props), reported
                # here so the client shows the same fingerprint as the real device.
                for label, key in (("wifi_ssid", "persist.l4.wifi.ssid"),
                                   ("wifi_bssid", "persist.l4.wifi.bssid"),
                                   ("bt_address", "persist.l4.bt.address"),
                                   ("bt_name", "persist.l4.bt.name")):
                    v = guest_prop(inst["port"], key)
                    if v:
                        detail[label] = v
                # Battery: redroid has no power_supply node, so the guest runs
                # /data/adb/service.d/battery.sh (magisk) which freezes a
                # plausible BatteryService state after boot. Report what the
                # guest actually exposes so the client shows the same level.
                try:
                    br = adb(inst["port"], "dumpsys battery", timeout=10)
                    bat = {}
                    for line in (br.stdout or "").splitlines():
                        if ":" not in line:
                            continue
                        k, v = line.split(":", 1)
                        k, v = k.strip(), v.strip()
                        if k in ("level", "scale", "status", "health", "present",
                                 "voltage", "temperature", "technology"):
                            bat[k] = v
                    if bat:
                        detail["battery"] = bat
                        # convenience fields for the desktop widget
                        try:
                            lv, sc = int(bat.get("level", 0)), int(bat.get("scale", 100))
                            detail["battery_pct"] = round(lv * 100.0 / sc, 1) if sc else 0
                        except (ValueError, ZeroDivisionError):
                            pass
                except Exception:
                    pass
                return self._ok(detail)

            return self._json({"code": 404, "msg": "not implemented: " + path}, 404)
        except subprocess.TimeoutExpired:
            return self._json({"code": 500, "msg": "timeout"}, 500)
        except Exception as e:                      # surface, never crash
            return self._json({"code": 500, "msg": str(e)}, 500)

    def _input(self, db_id, body):
        inst = find_instance(db_id)
        if not inst:
            return self._json({"code": 404, "msg": "no such instance"}, 404)
        if instance_state(inst) != "running":
            return self._json({"code": 409, "msg": "instance not running"}, 409)
        act = body.get("action") or body.get("t") or ""
        port = inst["port"]
        try:
            if act == "tap":
                adb(port, "input tap %d %d" % (int(body["x"]), int(body["y"])))
            elif act == "swipe":
                adb(port, "input swipe %d %d %d %d %d" % (
                    int(body["x"]), int(body["y"]),
                    int(body["x2"]), int(body["y2"]),
                    int(body.get("ms", 300))))
            elif act == "key":
                adb(port, "input keyevent %d" % int(body.get("key") or body.get("code")))
            elif act == "text":
                txt = str(body.get("text", ""))[:200]
                txt = "".join(c for c in txt if c.isalnum() or c in " %s._@-/:")
                if txt:
                    adb(port, "input text " + txt.replace(" ", "%s"))
            else:
                return self._json({"code": 400, "msg": "bad action " + str(act)}, 400)
        except (KeyError, ValueError, TypeError) as e:
            return self._json({"code": 400, "msg": "bad input: %s" % e}, 400)
        return self._ok({})


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
