#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# PC Stats Dashboard — sampler (stats.py)
# Runs once per poll, prints one line of JSON. CPU is sampled over ~0.35 s
# with psutil.cpu_percent; network/disk rates are deltas over the same window.
# All readings degrade gracefully to — / null instead of breaking.

import json
import platform
import re
import socket
import sys
import time

try:
    import psutil
except Exception:
    psutil = None


# ---------------------------------------------------------------- helpers
def _short_cpu_model():
    try:
        with open("/proc/cpuinfo") as f:
            for line in f:
                if line.startswith("model name"):
                    model = line.split(":", 1)[1].strip()
                    model = re.sub(r"\s+", " ", model)
                    model = re.sub(
                        r"(Intel|AMD|AuthenticAMD|GenuineIntel)\s*", "", model, flags=re.I
                    )
                    model = re.sub(r"\s*\(R\)|\(TM\)", "", model)
                    model = re.sub(r"\s+CPU\s+", " ", model)
                    return model.strip()[:60]
    except Exception:
        pass
    return platform.processor() or platform.machine()


def _gpu_name():
    try:
        import subprocess
        out = subprocess.check_output(
            ["lspci", "-d", "::0300", "-mm"],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        for line in out.splitlines():
            parts = [p.strip('"') for p in line.split('" "')]
            if len(parts) >= 4:
                return parts[3]
    except Exception:
        pass
    return None


def _temps_sysfs():
    """Fallback when psutil.sensors_temperatures() returns nothing."""
    out = {}
    try:
        import os
        base = "/sys/class/hwmon"
        if os.path.isdir(base):
            for d in os.listdir(base):
                path = os.path.join(base, d)
                try:
                    with open(os.path.join(path, "name")) as f:
                        name = f.read().strip()
                except Exception:
                    name = d
                entries = []
                for f in os.listdir(path):
                    if f.startswith("temp") and f.endswith("_input"):
                        label = f[:-6]
                        lpath = os.path.join(path, label + "_label")
                        try:
                            val = int(open(os.path.join(path, f)).read().strip()) / 1000.0
                        except Exception:
                            continue
                        try:
                            with open(lpath) as lf:
                                label = lf.read().strip()
                        except Exception:
                            pass
                        entries.append((label, val))
                if entries:
                    out[name] = entries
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