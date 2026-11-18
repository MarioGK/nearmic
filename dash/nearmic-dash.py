#!/usr/bin/env python3
"""NearMic Console: one local page on 127.0.0.1:8080, live desktop metrics.

Standard library only. Runs as a normal user; it needs the user's PipeWire
and systemd session for `nearmic status`, `pw-record` and `systemctl --user`.

Nothing is sampled while no browser is watching: the sampler thread sleeps
until a client asked for data in the last 15 s, and the input meter (a
pw-record tap on the configured capture source) only runs during that time.
"""
import glob
import json
import math
import os
import socket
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
CONFIG_KEYS = ("profile", "engine", "mode", "listen", "gain_db", "source",
               "threads", "cpu_budget")

state = {"ts": 0}
lock = threading.Lock()
last_client = 0.0
levels = {"l": -120.0, "pl": -120.0, "ok": False}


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


def cpu_usage():
    out = []
    for line in rd("/proc/stat").splitlines():
        if not line.startswith("cpu"):
            break
        p = line.split()
        vals = list(map(int, p[1:9]))
        idle, total = vals[3] + vals[4], sum(vals)
        old = _prev.get("cpu" + p[0])
        _prev["cpu" + p[0]] = (idle, total)
        pct = 0.0
        if old and total > old[1]:
            pct = 100.0 * (1 - (idle - old[0]) / (total - old[1]))
        out.append(round(max(0.0, pct), 1))
    return out  # [all, cpu0..cpuN]


def meminfo():
    m = {}
    for line in rd("/proc/meminfo").splitlines():
        k, v = line.split(":")
        m[k] = int(v.split()[0]) * 1024
    return {
        "total": m.get("MemTotal", 0), "avail": m.get("MemAvailable", 0),
        "cached": m.get("Cached", 0) + m.get("Buffers", 0),
        "swap_total": m.get("SwapTotal", 0), "swap_free": m.get("SwapFree", 0),
    }


def psi(kind):
    line = rd("/proc/pressure/" + kind).splitlines()
    try:
        return float(line[0].split("avg10=")[1].split()[0])
    except (IndexError, ValueError):
        return 0.0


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
    cpu = cpu_usage()
    temps = {}
    for z in glob.glob("/sys/class/thermal/thermal_zone*"):
        temps[rd(z + "/type").replace("-thermal", "")] = int(rd(z + "/temp", "0")) / 1000.0
    load = rd("/proc/loadavg").split()
    return {
        "ts": now, "uptime": float(rd("/proc/uptime", "0").split()[0]),
        "cpu": cpu[0] if cpu else 0, "cores": cpu[1:], "temps": temps,
        "load": [float(x) for x in load[:3]], "procs": load[3] if len(load) > 3 else "",
        "mem": meminfo(), "psi": {k: psi(k) for k in ("cpu", "memory", "io")},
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
               "-p", "ActiveEnterTimestamp", "-p", "Result"])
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
        "sources": sources_list(),
    }


def static():
    osr = dict(l.split("=", 1) for l in rd("/etc/os-release").splitlines() if "=" in l)
    return {
        "host": socket.gethostname(),
        "os": osr.get("PRETTY_NAME", "").strip('"'), "kernel": os.uname().release,
        "ncpu": os.cpu_count(),
    }


# ------------------------------------------------------------- level meter
def meter():
    """Peak/RMS of the configured capture source while a browser is watching.

    The node comes from the `source=` key of `nearmic status` (the configured
    real microphone); when the daemon runs with an empty source the meter taps
    the published processed `nearmic` source instead.
    """
    while True:
        if time.time() - last_client > 15:
            levels["ok"] = False
            time.sleep(1)
            continue
        kv = status_kv()
        node = kv.get("source", "").strip() if kv else ""
        if kv and not node:
            node = "nearmic"
        if not node:
            levels["ok"] = False
            time.sleep(3)
            continue
        try:
            p = subprocess.Popen(["pw-record", "--target", node, "-P", "node.name=nearmic-dash-meter",
                                  "--rate", "48000", "--channels", "1", "--format", "s16", "--raw", "-"],
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        except OSError:
            time.sleep(5)
            continue
        chunk = 4800 * 2  # 100 ms of mono s16
        fed = False
        try:
            while time.time() - last_client <= 15:
                buf = p.stdout.read(chunk)
                if len(buf) < chunk:
                    break
                fed = True
                ch = struct.unpack("<%dh" % (len(buf) // 2), buf)
                peak = max(1, max(abs(min(ch)), abs(max(ch))))
                rms = max(1.0, math.sqrt(sum(x * x for x in ch[::4]) / (len(ch) // 4)))
                levels["l"] = round(20 * math.log10(rms / 32768.0), 1)
                levels["pl"] = round(20 * math.log10(peak / 32768.0), 1)
                levels["ok"] = True
        finally:
            p.kill()
            p.wait()
            levels["ok"] = False
        time.sleep(1 if fed else 3)


def sampler():
    info = static()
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
            data["info"] = info
            with lock:
                state.clear()
                state.update(data)
        except Exception as exc:  # keep serving the last good sample
            with lock:
                state["error"] = repr(exc)
        time.sleep(max(0.05, 1.0 - (time.time() - t0)))


# --------------------------------------------------------------- mic A/B test
# Records the same room twice - once through NearMic, once from the raw
# configured microphone - so one person can hear the difference with their own
# voice. One recording at a time; each side keeps only its latest take.
TAKE_SECONDS = 5
mictest = {"busy": False, "src": None, "takes": {}}  # takes[src] = dict
MICTEST_LOCK = threading.Lock()


def wav_levels(path):
    """peak/rms dBFS and duration of a mono s16 wav, stdlib only."""
    import array
    import wave
    with wave.open(path) as w:
        n, ch = w.getnframes(), w.getnchannels()
        a = array.array("h", w.readframes(n))
    if ch == 2:
        a = array.array("h", a[0::2])
    if not a:
        return {"peak": -120.0, "rms": -120.0, "dur": 0.0}
    peak = max(1, max(abs(x) for x in a))
    rms = max(1.0, math.sqrt(sum(x * x for x in a) / len(a)))
    db = lambda v: round(20 * math.log10(v / 32768.0), 1)
    return {"peak": db(peak), "rms": db(rms), "dur": round(len(a) / 48000.0, 2)}


def mictest_record(src, node, path):
    try:
        subprocess.run(["timeout", "-s", "INT", str(TAKE_SECONDS), "pw-record", "--target", node,
                        "-P", "node.name=nearmic-dash-test",
                        "--rate", "48000", "--channels", "1", "--format", "s16", path],
                       capture_output=True, timeout=TAKE_SECONDS + 5)
        info = wav_levels(path)
        info.update({"ts": time.time(), "file": path, "error": ""})
    except Exception as exc:
        info = {"ts": time.time(), "file": path, "error": repr(exc),
                "peak": -120.0, "rms": -120.0, "dur": 0.0}
    with MICTEST_LOCK:
        mictest["takes"][src] = info
        mictest["busy"] = False
        mictest["src"] = None


def mictest_start(src):
    if src not in ("nearmic", "raw"):
        return 400, {"error": "src must be nearmic or raw"}
    with MICTEST_LOCK:
        if mictest["busy"]:
            return 409, {"error": "a recording is already running"}
        if src == "nearmic":
            node = "nearmic"
        else:
            kv = status_kv()
            node = kv.get("source", "").strip() if kv else ""
            if not node:
                return 400, {"error": "no configured raw microphone (set source in the NearMic config)"}
        mictest["busy"] = True
        mictest["src"] = src
    path = "/tmp/nearmic-mictest-%s.wav" % src
    threading.Thread(target=mictest_record, args=(src, node, path), daemon=True).start()
    return 200, {"recording": src, "seconds": TAKE_SECONDS, "node": node}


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
        elif path == "/mictest/start":
            last_client = time.time()
            src = (self.path.split("?", 1)[1].split("=", 1)[-1] if "?" in self.path else "")
            code, body = mictest_start(src)
            self.send(code, "application/json", json.dumps(body).encode())
        elif path == "/source/set":
            last_client = time.time()
            qs = urllib.parse.parse_qs(self.path.split("?", 1)[1] if "?" in self.path else "")
            name = (qs.get("name") or [""])[0]
            if not name:
                self.send(400, "application/json", b'{"ok": false, "output": "name required"}')
                return
            try:
                r = subprocess.run([NEARMIC, "source", name], capture_output=True, text=True, timeout=10)
                out = (r.stdout + r.stderr).strip().splitlines()
                body = json.dumps({"ok": r.returncode == 0, "output": out[0] if out else ""}).encode()
                self.send(200 if r.returncode == 0 else 500, "application/json", body)
            except (OSError, subprocess.SubprocessError) as exc:
                self.send(500, "application/json", json.dumps({"ok": False, "output": repr(exc)}).encode())
        elif path == "/mictest/status":
            last_client = time.time()
            with MICTEST_LOCK:
                body = json.dumps(mictest).encode()
            self.send(200, "application/json", body)
        elif path.startswith("/mictest/play/"):
            src = path.rsplit("/", 1)[-1]
            with MICTEST_LOCK:
                take = mictest["takes"].get(src)
            if not take or take.get("error"):
                self.send(404, "text/plain", b"no take")
                return
            try:
                with open(take["file"], "rb") as f:
                    body = f.read()
                self.send(200, "audio/wav", body)
            except OSError:
                self.send(404, "text/plain", b"take vanished")
        else:
            self.send(404, "text/plain", b"not found")


if __name__ == "__main__":
    os.environ.setdefault("XDG_RUNTIME_DIR", "/run/user/%d" % os.getuid())
    threading.Thread(target=sampler, daemon=True).start()
    threading.Thread(target=meter, daemon=True).start()
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
