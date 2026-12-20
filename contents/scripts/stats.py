#!/usr/bin/env python3
"""PC stats sampler for the PC Stats Dashboard plasmoid.

Prints exactly one line of JSON with current CPU / memory / disk /
network / temperature / fan / battery readings, plus top processes
by memory.  Rates (network, disk IO) are measured over the short
CPU-sampling interval (~0.35 s) so the values are real and current
instead of averages since boot.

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
import subprocess
import sys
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


def _gpu_name():
    """Resolve once, then cache in /tmp (lspci every poll is wasteful)."""
    cache = "/tmp/pcstats-gpu.txt"
    try:
        with open(cache) as fh:
            name = fh.read().strip()
            if name:
                return name
    except Exception:
        pass
    name = "GPU"
    try:
        out = subprocess.run(
            ["lspci"], capture_output=True, text=True, timeout=3
        ).stdout
        for line in out.splitlines():
            if "VGA compatible controller" in line or "3D controller" in line:
                name = line.split(":", 2)[-1].strip()
                name = re.sub(r"\s*\(rev .*\)\s*$", "", name)
                name = name.replace("Intel Corporation", "Intel")
                name = re.sub(r"\s+", " ", name).strip()
                break
    except Exception:
        pass
    try:
        with open(cache, "w") as fh:
            fh.write(name)
    except Exception:
        pass
    return name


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
        if "coretemp" in chip_l:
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


def _primary_iface(counters):
    """Pick the busiest non-loopback interface that moved recently."""
    best, best_bytes = None, -1
    for name, io in counters.items():
        if name == "lo" or name.startswith(("docker", "veth", "br-")):
            continue
        total = getattr(io, "bytes_recv", 0) + getattr(io, "bytes_sent", 0)
        if total > best_bytes:
            best, best_bytes = name, total
    return best


# ---------------------------------------------------------------- main
def collect():
    data = {
        "host": socket.gethostname(),
        "cpu_model": _short_cpu_model(),
        "gpu_name": _gpu_name(),
        "kernel": platform.release(),
        "ts": int(time.time()),
    }
    if psutil is None:
        data["error"] = "psutil is not installed"
        return data

    # --- sampling window: CPU blocks ~0.35 s, net/disk are delta'd over it
    try:
        net_before = psutil.net_io_counters(pernic=True)
    except Exception:
        net_before = {}
    try:
        disk_before = psutil.disk_io_counters()
    except Exception:
        disk_before = None

    t0 = time.monotonic()
    try:
        percpu = psutil.cpu_percent(interval=0.35, percpu=True)
    except Exception:
        percpu = []
    dt = max(time.monotonic() - t0, 0.01)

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
        try:
            disk_after = psutil.disk_io_counters()
            if disk_before and disk_after:
                disk["read_bps"] = max(
                    0, int((disk_after.read_bytes - disk_before.read_bytes) / dt)
                )
                disk["write_bps"] = max(
                    0, int((disk_after.write_bytes - disk_before.write_bytes) / dt)
                )
        except Exception:
            pass
        data["disk"] = disk
    except Exception:
        data["disk"] = None

    # --- network: primary interface rates
    try:
        net_after = psutil.net_io_counters(pernic=True)
        iface = _primary_iface(net_after)
        net = {"iface": iface, "down_bps": 0, "up_bps": 0,
               "down_total": 0, "up_total": 0}
        if iface and iface in net_before and iface in net_after:
            before, after = net_before[iface], net_after[iface]
            net["down_bps"] = max(0, int((after.bytes_recv - before.bytes_recv) / dt))
            net["up_bps"] = max(0, int((after.bytes_sent - before.bytes_sent) / dt))
            net["down_total"] = after.bytes_recv
            net["up_total"] = after.bytes_sent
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
        by_name = {}
        for p in psutil.process_iter(["name", "memory_percent", "memory_info"]):
            try:
                info = p.info
                rss = info["memory_info"].rss if info.get("memory_info") else 0
                if rss and info.get("memory_percent"):
                    agg = by_name.setdefault(
                        info["name"], {"name": info["name"], "mem_percent": 0.0, "rss": 0}
                    )
                    agg["rss"] += int(rss)
                    agg["mem_percent"] += float(info["memory_percent"])
            except Exception:
                continue
        procs = sorted(by_name.values(), key=lambda x: x["rss"], reverse=True)
        for proc in procs:
            proc["mem_percent"] = round(proc["mem_percent"], 1)
        data["top"] = procs[:4]
    except Exception:
        data["top"] = []

    return data


if __name__ == "__main__":
    try:
        print(json.dumps(collect(), separators=(",", ":")))
    except Exception as exc:  # widget must never see a bare traceback
        print(json.dumps({"error": str(exc)}))
    sys.exit(0)
