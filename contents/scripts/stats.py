#!/usr/bin/env python3
"""PC stats sampler for the PC Stats Dashboard plasmoid.

Prints exactly one line of JSON with current CPU / memory / disk /
network / temperature / fan / battery readings, plus top processes
by memory.

CPU load and network / disk rates are deltas against the counters
saved by the previous run (in $XDG_RUNTIME_DIR), so they cover the
whole refresh interval and the script never has to sleep.  On the
first run, or if the saved state is stale, it falls back to a short
~0.35 s sampling window.

Requires python3 + psutil (both present on CachyOS by default on
this machine).  Temperature/fan reads fall back to plain sysfs
hwmon files when psutil cannot provide them.  Never raises: any
failing section is reported as null so the widget keeps rendering.
"""
import json
import os
import platform
import re
import socket
import sys
import tempfile
import time

try:
    import psutil
except Exception:  # pragma: no cover - psutil is present on target
    psutil = None


# ---------------------------------------------------------------- helpers
def _short_cpu_model():
    try:
        with open("/proc/cpuinfo") as fh:
            for line in fh:
                if line.startswith("model name"):
                    name = line.split(":", 1)[1].strip()
                    name = name.replace("(R)", "").replace("(TM)", "")
                    name = re.sub(r"\s*CPU @ .*", "", name)
                    return re.sub(r"\s+", " ", name).strip()
    except Exception:
        pass
    return platform.processor() or "CPU"


# State carried between runs.  $XDG_RUNTIME_DIR is per-user, mode 0700
# and on tmpfs, so this is private and never touches the disk.
_STATE_DIR = os.environ.get("XDG_RUNTIME_DIR") or tempfile.gettempdir()
_STATE_FILE = os.path.join(_STATE_DIR, "pcstats-dashboard.json")
_STATE_MIN_AGE = 0.25   # s: shorter windows are too noisy to use
_STATE_MAX_AGE = 65.0   # s: refresh interval tops out at 30 s


def _load_state():
    try:
        with open(_STATE_FILE) as fh:
            state = json.load(fh)
        age = time.monotonic() - float(state["t"])
        if _STATE_MIN_AGE <= age <= _STATE_MAX_AGE:
            return state
    except Exception:
        pass
    return None


def _save_state(state):
    # write-then-rename so a concurrent reader never sees a partial file
    try:
        tmp = "%s.%d" % (_STATE_FILE, os.getpid())
        with open(tmp, "w") as fh:
            json.dump(state, fh)
        os.replace(tmp, _STATE_FILE)
    except Exception:
        pass


def _cpu_snapshot():
    """Per-CPU [busy, total] jiffies, using psutil's own accounting."""
    out = []
    for t in psutil.cpu_times(percpu=True):
        total = sum(t)
        # guest time is already counted in user/nice on Linux
        total -= getattr(t, "guest", 0) + getattr(t, "guest_nice", 0)
        idle = t.idle + getattr(t, "iowait", 0)
        out.append([total - idle, total])
    return out


def _cpu_percent(before, after):
    pct = []
    for (b0, t0), (b1, t1) in zip(before, after):
        dt = t1 - t0
        pct.append(round(max(0.0, min(100.0, (b1 - b0) / dt * 100)), 1) if dt > 0 else 0.0)
    return pct


_VIRTUAL_DISKS = ("loop", "zram", "ram", "dm-", "md")


def _disk_snapshot():
    """[read_bytes, write_bytes] summed over physical disks only.

    psutil's aggregate already skips partitions but still counts zram
    (swap on CachyOS) and loop devices, which aren't real disk IO.
    """
    rd = wr = 0
    for name, io in psutil.disk_io_counters(perdisk=True).items():
        if name.startswith(_VIRTUAL_DISKS) or not os.path.exists(
            "/sys/block/%s/device" % name
        ):
            continue  # virtual device or a partition
        rd += io.read_bytes
        wr += io.write_bytes
    return [rd, wr]


def _temps_sysfs():
    """Fallback: read hwmon directly -> {chip: [(label, celsius), ...]}"""
    out = {}
    base = "/sys/class/hwmon"
    try:
        for chip in sorted(os.listdir(base)):
            cdir = os.path.join(base, chip)
            try:
                with open(os.path.join(cdir, "name")) as fh:
                    cname = fh.read().strip()
            except Exception:
                continue
            entries = []
            for fn in sorted(os.listdir(cdir)):
                if fn.startswith("temp") and fn.endswith("_input"):
                    tag = fn[: -len("_input")]
                    try:
                        with open(os.path.join(cdir, fn)) as fh:
                            val = int(fh.read().strip()) / 1000.0
                        label = ""
                        lpath = os.path.join(cdir, tag + "_label")
                        if os.path.exists(lpath):
                            with open(lpath) as fh:
                                label = fh.read().strip()
                        entries.append((label, round(val, 1)))
                    except Exception:
                        continue
            if entries:
                out[cname] = entries
    except Exception:
        pass
    return out


def _parse_temps(raw):
    """raw: {chip: [(label, celsius), ...]} -> tidy dict for the widget."""
    temps = {
        "cpu_package": None,
        "cpu_cores": [],
        "pch": None,
        "nvme": None,
        "wifi": None,
    }
    for chip, entries in raw.items():
        chip_l = chip.lower()
        if chip_l in ("k10temp", "zenpower"):  # AMD: Tctl/Tdie ~ package
            for label, val in entries:
                if label.lower() in ("tctl", "tdie") or temps["cpu_package"] is None:
                    temps["cpu_package"] = val
        elif "coretemp" in chip_l:
            cores = []
            for label, val in entries:
                if "package" in label.lower():
                    temps["cpu_package"] = val
                elif label.lower().startswith("core"):
                    m = re.search(r"(\d+)", label)
                    cores.append((int(m.group(1)) if m else 99, val))
            temps["cpu_cores"] = [v for _, v in sorted(cores)]
            if temps["cpu_package"] is None and temps["cpu_cores"]:
                temps["cpu_package"] = max(temps["cpu_cores"])
        elif "nvme" in chip_l:
            for label, val in entries:
                if "composite" in label.lower() or temps["nvme"] is None:
                    temps["nvme"] = val
                    if "composite" in label.lower():
                        break
        elif "pch" in chip_l:
            if entries:
                temps["pch"] = entries[0][1]
        elif "iwlwifi" in chip_l or "wifi" in chip_l:
            if entries:
                temps["wifi"] = entries[0][1]
    return temps


def _first_fan(raw):
    try:
        for fans in (raw or {}).values():
            for fan in fans:
                return int(fan.current)
    except Exception:
        pass
    return None


def _default_route_iface():
    """Interface carrying the IPv4 default route (lowest metric wins)."""
    best, best_metric = None, None
    try:
        with open("/proc/net/route") as fh:
            next(fh)  # header
            for line in fh:
                f = line.split()
                if len(f) > 6 and f[1] == "00000000" and int(f[3], 16) & 0x1:
                    metric = int(f[6])
                    if best_metric is None or metric < best_metric:
                        best, best_metric = f[0], metric
    except Exception:
        pass
    return best


def _primary_iface(counters):  # counters: {name: [bytes_recv, bytes_sent]}
    """The default-route interface, else the busiest physical-looking one.

    Total bytes since boot is only a fallback: it would keep showing an
    old ethernet link after switching to Wi-Fi.
    """
    iface = _default_route_iface()
    if iface and iface in counters:
        return iface
    best, best_bytes = None, -1
    for name, io in counters.items():
        if name == "lo" or name.startswith(
            ("docker", "veth", "br-", "virbr", "tun", "tap", "wg", "tailscale")
        ):
            continue
        total = io[0] + io[1]  # [bytes_recv, bytes_sent]
        if total > best_bytes:
            best, best_bytes = name, total
    return best


# ---------------------------------------------------------------- main
def collect():
    data = {
        "host": socket.gethostname(),
        "cpu_model": _short_cpu_model(),
        "kernel": platform.release(),
        "ts": int(time.time()),
    }
    if psutil is None:
        data["error"] = "psutil is not installed"
        return data

    # --- counters: delta against the previous run's snapshot, or, with
    #     no usable snapshot, against one taken ~0.35 s ago
    def snapshot():
        snap = {"t": time.monotonic()}
        try:
            snap["cpu"] = _cpu_snapshot()
        except Exception:
            snap["cpu"] = []
        try:
            snap["net"] = {
                k: [v.bytes_recv, v.bytes_sent]
                for k, v in psutil.net_io_counters(pernic=True).items()
            }
        except Exception:
            snap["net"] = {}
        try:
            snap["disk"] = _disk_snapshot()
        except Exception:
            snap["disk"] = None
        return snap

    prev = _load_state()
    if prev is None:
        prev = snapshot()
        time.sleep(0.35)
    cur = snapshot()
    _save_state(cur)
    dt = max(cur["t"] - float(prev["t"]), 0.01)

    try:
        percpu = _cpu_percent(prev.get("cpu") or [], cur["cpu"])
        if len(percpu) != len(cur["cpu"]):  # CPU hot-plugged since last run
            percpu = []
    except Exception:
        percpu = []

    data["cpu_percent"] = round(sum(percpu) / len(percpu), 1) if percpu else 0.0
    data["cpu_percpu"] = [round(float(x), 1) for x in percpu]
    data["cpu_logical"] = psutil.cpu_count(logical=True) or len(percpu)
    data["cpu_physical"] = psutil.cpu_count(logical=False)

    try:
        freq = psutil.cpu_freq()
        data["cpu_freq"] = (
            {
                "current": round(freq.current),
                "min": round(freq.min),
                "max": round(freq.max),
            }
            if freq
            else None
        )
    except Exception:
        data["cpu_freq"] = None

    try:
        data["load"] = [round(x, 2) for x in psutil.getloadavg()]
    except Exception:
        data["load"] = [0, 0, 0]
    data["uptime_sec"] = int(time.time() - psutil.boot_time())

    # --- memory / swap
    try:
        vm = psutil.virtual_memory()
        data["mem"] = {
            "total": vm.total,
            "used": vm.used,
            "available": vm.available,
            "percent": round(vm.percent, 1),
            "cached": getattr(vm, "cached", 0),
            "buffers": getattr(vm, "buffers", 0),
            "shared": getattr(vm, "shared", 0),
        }
    except Exception:
        data["mem"] = None
    try:
        sm = psutil.swap_memory()
        data["swap"] = {
            "total": sm.total,
            "used": sm.used,
            "percent": round(sm.percent, 1),
        }
    except Exception:
        data["swap"] = None

    # --- disk (root filesystem) + IO rates
    try:
        du = psutil.disk_usage("/")
        disk = {"total": du.total, "used": du.used, "free": du.free,
                "percent": round(du.percent, 1),
                "read_bps": None, "write_bps": None}
        d0, d1 = prev.get("disk"), cur["disk"]
        if d0 and d1:
            disk["read_bps"] = max(0, int((d1[0] - d0[0]) / dt))
            disk["write_bps"] = max(0, int((d1[1] - d0[1]) / dt))
        data["disk"] = disk
    except Exception:
        data["disk"] = None

    # --- network: primary interface rates
    try:
        n0, n1 = prev.get("net") or {}, cur["net"]
        iface = _primary_iface(n1)
        net = {"iface": iface, "down_bps": 0, "up_bps": 0,
               "down_total": 0, "up_total": 0}
        if iface in n1:
            net["down_total"], net["up_total"] = n1[iface]
            if iface in n0:
                net["down_bps"] = max(0, int((n1[iface][0] - n0[iface][0]) / dt))
                net["up_bps"] = max(0, int((n1[iface][1] - n0[iface][1]) / dt))
        data["net"] = net
    except Exception:
        data["net"] = None

    # --- temperatures + fan
    try:
        raw = psutil.sensors_temperatures()
        raw = {
            chip: [(t.label, float(t.current)) for t in entries]
            for chip, entries in (raw or {}).items()
        }
        if not raw:
            raw = _temps_sysfs()
    except Exception:
        raw = _temps_sysfs()
    data["temps"] = _parse_temps(raw)
    try:
        data["fan_rpm"] = _first_fan(psutil.sensors_fans())
    except Exception:
        data["fan_rpm"] = None

    # --- battery
    try:
        bat = psutil.sensors_battery()
        data["battery"] = (
            {
                "percent": round(bat.percent),
                "plugged": bool(bat.power_plugged),
                "secsleft": bat.secsleft if bat.secsleft and bat.secsleft > 0 else None,
            }
            if bat
            else None
        )
    except Exception:
        data["battery"] = None

    # --- top processes by memory (instantaneous, no sampling needed)
    try:
        total = (data.get("mem") or {}).get("total") or psutil.virtual_memory().total
        by_name = {}
        for p in psutil.process_iter(["name", "memory_info"]):
            try:
                info = p.info
                rss = info["memory_info"].rss if info.get("memory_info") else 0
                if rss and info.get("name"):
                    by_name[info["name"]] = by_name.get(info["name"], 0) + int(rss)
            except Exception:
                continue
        top = sorted(by_name.items(), key=lambda kv: kv[1], reverse=True)[:4]
        data["top"] = [
            {"name": n, "rss": rss, "mem_percent": round(rss / total * 100, 1)}
            for n, rss in top
        ]
    except Exception:
        data["top"] = []

    return data


if __name__ == "__main__":
    try:
        print(json.dumps(collect(), separators=(",", ":")))
    except Exception as exc:  # widget must never see a bare traceback
        print(json.dumps({"error": str(exc)}))
    sys.exit(0)
