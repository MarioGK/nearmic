#!/usr/bin/env python3
"""NearMic Console: one local page on 127.0.0.1:8080.

Standard library only. Runs as a normal user; it needs the user's PipeWire
and systemd session for `nearmic status`, `pw-record` and `systemctl --user`.

The console is about the NearMic application, not the machine: CPU, memory,
engine state, services, config, the input meter, the microphone picker and
the live test (hear yourself with the FastEnhancer engine on or off, with
the latency on screen). Nothing is sampled while no browser is watching: the
sampler thread sleeps until a client asked for data in the last 15 s, and the
input meter (a pw-record tap on the configured capture source) only runs then.
"""
import glob
import json
import math
import os
import struct
import subprocess
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("NEARMIC_DASH_PORT", "8080"))
HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser("~")
NEARMIC = os.path.join(HOME, ".local/bin/nearmic")
CONFIG = os.path.join(HOME, ".config/nearmic/config.toml")
USER_UNITS = ["nearmic"]
CONFIG_KEYS = ("profile", "engine", "mode", "listen", "gain_db", "latency",
               "source", "threads", "cpu_budget")
# Live-test switches: path -> (nearmic command, query key, allowed values or
# None for any engine name).
CONTROL = {
    "/engine/set": ("engine", "name", None),
    "/mode/set": ("mode", "name", ("suppress", "bypass", "mute")),
    "/listen/set": ("listen", "on", ("0", "1")),
    "/latency/set": ("latency", "mode", ("low", "normal")),
}

state = {"ts": 0}
lock = threading.Lock()
last_client = 0.0
levels = {
    "raw": {"l": -120.0, "pl": -120.0, "ok": False},
    "out": {"l": -120.0, "pl": -120.0, "ok": False},
}


def rd(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def run(cmd, timeout=4):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


# ---------------------------------------------------------------- fast (1 s)
_prev = {}


def rate(key, value, now):
    """Per-second rate of a monotonically increasing counter."""
    old = _prev.get(key)
    _prev[key] = (value, now)
    if not old or now <= old[1]:
        return 0.0
    return max(0.0, (value - old[0]) / (now - old[1]))


def nearmic_proc(now):
    """CPU % and memory of the NearMic daemon, from /proc."""
    pid = _prev.get("nm_pid")
    if not pid or not os.path.exists("/proc/%s/stat" % pid):
        pid = None
        for d in glob.glob("/proc/[0-9]*"):
            if rd(d + "/cmdline").replace("\0", " ").strip().endswith("nearmic run"):
                pid = d.rsplit("/", 1)[1]
                break
        _prev["nm_pid"] = pid
    if not pid:
        return None
    st = rd("/proc/%s/stat" % pid).rsplit(")", 1)[-1].split()
    try:
        ticks = int(st[11]) + int(st[12])
        rss = int(st[21]) * os.sysconf("SC_PAGE_SIZE")
        threads = int(st[17])
    except (IndexError, ValueError):
        return None
    cpu = 100.0 * rate("nm_cpu", ticks / os.sysconf("SC_CLK_TCK"), now)
    return {"pid": int(pid), "cpu": round(cpu, 1), "rss": rss, "threads": threads}


def fast():
    now = time.time()
    return {
        "ts": now,
        "nm_proc": nearmic_proc(now), "levels": dict(levels),
    }


# ---------------------------------------------------------------- slow (4 s)
def status_kv():
    """Key=value dict from `nearmic status` (it prints on stderr)."""
    try:
        r = subprocess.run([NEARMIC, "status"], capture_output=True, text=True, timeout=4)
        text = r.stdout + r.stderr
    except (OSError, subprocess.SubprocessError):
        return {}
    kv = {}
    for line in text.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            kv[k] = v
    return kv


def nearmic_status(now):
    kv = status_kv()
    for k in ("in_total", "out_total", "played_total"):
        try:
            kv[k + "_rate"] = round(rate("nm_" + k, int(kv[k]), now))
        except (KeyError, ValueError):
            pass
    return kv


def engines_list():
    """What this binary can run, from `nearmic engines`: name, available, and
    the reason when it is not."""
    res = []
    for line in run([NEARMIC, "engines"]).splitlines():
        parts = line.split()
        if len(parts) < 2 or parts[1] not in ("yes", "no"):
            continue
        res.append({"name": parts[0], "ok": parts[1] == "yes",
                    "reason": " ".join(parts[2:])})
    return res


def default_sink():
    """Description of the sink the live monitor plays to: the starred one."""
    audio = run(["wpctl", "status"])
    audio = audio.split("\nVideo")[0] if audio else ""
    inside = False
    for line in audio.splitlines():
        s = line.strip(" │├└─").strip()
        if s.startswith("Sinks:"):
            inside = True
            continue
        if not inside:
            continue
        if s.startswith("Sources:") or s.startswith("Filters:"):
            break
        if "*" in s:
            desc = s.split("[", 1)[0].lstrip("* ").strip()
            return desc.split(".", 1)[1].strip() if "." in desc else desc
    return ""


def nearmic_control(command, value):
    """Run one live switch against the daemon. Every control prints key=value
    on its first line when the daemon took it."""
    try:
        r = subprocess.run([NEARMIC, command, value], capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.SubprocessError) as exc:
        return False, repr(exc)
    out = (r.stdout + r.stderr).strip().splitlines()
    first = out[0] if out else ""
    return r.returncode == 0 and first.startswith(command + "="), first


def config_read():
    """The few config.toml keys worth showing, read with a line parser."""
    cfg = {}
    for line in rd(CONFIG).splitlines():
        line = line.split("#", 1)[0].strip()
        if "=" not in line:
            continue
        k, v = (x.strip() for x in line.split("=", 1))
        cfg[k] = v.strip('"')
    return {k: cfg.get(k, "") for k in CONFIG_KEYS}


def units():
    res = {}
    out = run(["systemctl", "--user", "is-active"] + USER_UNITS).split()
    for u, s in zip(USER_UNITS, out):
        res[u] = s
    return res


def unit_detail():
    out = run(["systemctl", "--user", "show", "nearmic.service", "--no-pager", "-p",
               "ActiveState", "-p", "SubState", "-p", "MainPID", "-p", "NRestarts",
               "-p", "ActiveEnterTimestamp", "-p", "Result",
               "-p", "MemoryCurrent", "-p", "MemoryPeak"])
    kv = {}
    for line in out.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            kv[k] = v
    return kv


def failed_units():
    out = run(["systemctl", "--user", "--failed", "--no-legend", "--plain"])
    return [l.split()[0] for l in out.splitlines() if l.split()]


def sources_list():
    """Real microphones NearMic could capture: audio sources from wpctl,
    minus NearMic itself and sink monitors. node.name is what
    `nearmic source` (and the config `source` key) wants."""
    out = run(["wpctl", "status"])
    audio = out.split("\nVideo")[0] if out else ""
    inside = False
    picked = []
    for line in audio.splitlines():
        s = line.strip(" │├└─").lstrip("* ").strip()
        if s.startswith("Sources:"):
            inside = True
            continue
        if inside and s.startswith("Filters:"):
            break
        if not inside:
            continue
        tok = s.split(".", 1)
        if tok[0].isdigit() and len(tok) == 2:
            picked.append((tok[0], "*" in line, tok[1].split("[")[0].strip()))
    res = []
    for sid, is_default, desc in picked:
        name = ""
        for ln in run(["wpctl", "inspect", sid]).splitlines():
            if "node.name = " in ln and '"' in ln:
                name = ln.split('"')[1]
                break
        if not name or name == "nearmic" or name.endswith(".monitor"):
            continue
        res.append({"name": name, "desc": desc or name, "default": is_default})
    return res


def slow():
    now = time.time()
    return {
        "nearmic": nearmic_status(now), "config": config_read(),
        "units": units(), "unit": unit_detail(), "failed": failed_units(),
        "sources": sources_list(), "engines": engines_list(), "sink": default_sink(),
    }


# ------------------------------------------------------------- level meters
def meter_tap(key, node_of):
    """Peak/RMS of one node while a browser is watching. Runs twice: `raw`
    taps the configured capture source (the real microphone) and `out` taps
    the published `nearmic` source (the processed signal), so the two graphs
    show exactly what the chain does."""
    while True:
        if time.time() - last_client > 15:
            levels[key]["ok"] = False
            time.sleep(1)
            continue
        node = node_of()
        if not node:
            levels[key]["ok"] = False
            time.sleep(3)
            continue
        try:
            p = subprocess.Popen(["pw-record", "--target", node,
                                  "-P", "node.name=nearmic-dash-meter-" + key,
                                  "--rate", "48000", "--channels", "1", "--format", "s16", "--raw", "-"],
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        except OSError:
            time.sleep(5)
            continue
        chunk = 4800 * 2  # 100 ms of mono s16
        fed = False
        last_resolve = time.time()
        try:
            while time.time() - last_client <= 15:
                buf = p.stdout.read(chunk)
                if len(buf) < chunk:
                    break
                fed = True
                ch = struct.unpack("<%dh" % (len(buf) // 2), buf)
                peak = max(1, max(abs(min(ch)), abs(max(ch))))
                rms = max(1.0, math.sqrt(sum(x * x for x in ch[::4]) / (len(ch) // 4)))
                levels[key]["l"] = round(20 * math.log10(rms / 32768.0), 1)
                levels[key]["pl"] = round(20 * math.log10(peak / 32768.0), 1)
                levels[key]["ok"] = True
                # Follow a live source switch: re-resolve every 2 s and reopen
                # the tap on the new node as soon as it changes, instead of
                # showing the old microphone until the tab is closed.
                if time.time() - last_resolve >= 2:
                    last_resolve = time.time()
                    if node_of() != node:
                        break
        finally:
            p.kill()
            p.wait()
            levels[key]["ok"] = False
        time.sleep(0.2 if fed else 3)


def raw_node():
    """The configured real microphone, from `nearmic status`."""
    kv = status_kv()
    return kv.get("source", "").strip() if kv else ""


def out_node():
    return "nearmic"


def sampler():
    slow_data, slow_at = {}, 0.0
    while True:
        if time.time() - last_client > 15:
            time.sleep(0.5)
            continue
        t0 = time.time()
        try:
            data = fast()
            if t0 - slow_at >= 4:
                slow_data, slow_at = slow(), t0
            data.update(slow_data)
            with lock:
                state.clear()
                state.update(data)
        except Exception as exc:  # keep serving the last good sample
            with lock:
                state["error"] = repr(exc)
        time.sleep(max(0.05, 1.0 - (time.time() - t0)))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send(self, code, ctype, body):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        global last_client
        path = self.path.split("?")[0]
        if path == "/api":
            last_client = time.time()
            with lock:
                body = json.dumps(state).encode()
            self.send(200, "application/json", body)
        elif path == "/levels":
            last_client = time.time()
            with lock:
                body = json.dumps(levels).encode()
            self.send(200, "application/json", body)
        elif path in ("/", "/index.html"):
            try:
                with open(os.path.join(HERE, "index.html"), "rb") as f:
                    self.send(200, "text/html; charset=utf-8", f.read())
            except OSError:
                self.send(500, "text/plain", b"index.html missing")
        elif path == "/source/set":
            last_client = time.time()
            qs = urllib.parse.parse_qs(self.path.split("?", 1)[1] if "?" in self.path else "")
            name = (qs.get("name") or [""])[0]
            if not name:
                self.send(400, "application/json", b'{"ok": false, "output": "name required"}')
                return
            ok, output = nearmic_control("source", name)
            self.send(200 if ok else 500, "application/json",
                      json.dumps({"ok": ok, "output": output}).encode())
        elif path in CONTROL:
            # Live-test switches. Each returns what the daemon answered.
            last_client = time.time()
            command, key, allowed = CONTROL[path]
            qs = urllib.parse.parse_qs(self.path.split("?", 1)[1] if "?" in self.path else "")
            value = (qs.get(key) or [""])[0]
            if not value or len(value) > 128 or (allowed is not None and value not in allowed):
                self.send(400, "application/json", json.dumps(
                    {"ok": False, "output": "%s must be %s" % (key, " or ".join(allowed or ["an engine name"]))}).encode())
                return
            if allowed is None and not all(c.isalnum() or c in ".-" for c in value):
                self.send(400, "application/json", b'{"ok": false, "output": "unknown engine name"}')
                return
            ok, output = nearmic_control(command, "on" if (command == "listen" and value == "1")
                                         else "off" if command == "listen" else value)
            self.send(200, "application/json", json.dumps({"ok": ok, "output": output}).encode())
        else:
            self.send(404, "text/plain", b"not found")


if __name__ == "__main__":
    os.environ.setdefault("XDG_RUNTIME_DIR", "/run/user/%d" % os.getuid())
    threading.Thread(target=sampler, daemon=True).start()
    threading.Thread(target=meter_tap, args=("raw", raw_node), daemon=True).start()
    threading.Thread(target=meter_tap, args=("out", out_node), daemon=True).start()
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
