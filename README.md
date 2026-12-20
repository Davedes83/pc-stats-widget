# PC Stats Dashboard — Plasma 6 desktop widget

A professional, dark-glass desktop widget showing live PC statistics on KDE
Plasma 6 (developed and tested on CachyOS, Plasma 6.8.4, Wayland).

## What it shows

| Section | Data |
| --- | --- |
| **Header** | Hostname, CPU model, uptime, 1/5/15 min load average |
| **CPU** | Overall % with a 2-minute history sparkline, per-thread bars (8 on a 4C/8T i5-10210U), package temperature, current/max frequency, core/thread count |
| **Memory** | Used / total with a segmented used+cached bar, cached/shared, swap usage (warns amber when swap is in use) |
| **Storage** | Root filesystem used/total + % (amber ≥ 80 %, red ≥ 90 %), live read/write rates of physical disks (zram/loop excluded), NVMe temperature |
| **Network** | Default-route interface (e.g. `wlan0`) live down/up rates and totals since boot |
| **Thermals** | CPU package, PCH, NVMe and fan RPM as colour-coded chips (grey → amber ≥ 70 °C → red ≥ 85 °C) |
| **Battery** | Percentage bar (red < 20 %, amber < 50 %), charging/full state, estimated time remaining when discharging |
| **Top processes** | Top 4 processes by memory (aggregated by name) |
| **Footer** | Kernel version, last-update time, shortcut to KDE System Monitor |

Temperatures adapt to this machine — CPU package/cores (`coretemp`, or `k10temp`/`zenpower` Tctl on AMD), PCH
(`pch_cannonlake`), NVMe composite, Wi-Fi radio — with a plain-sysfs hwmon
fallback if psutil has no sensor data. Everything degrades gracefully to
`—` instead of breaking.

Right-click the widget → **Configure PC Stats Dashboard…** to change the
refresh interval (default 2 s, 1–30 s), temperature unit (°C/°F) and whether
the top-processes section is shown.

## Requirements

- KDE Plasma 6 (Wayland or X11)
- `python3` with `psutil` (`sudo pacman -S python-psutil` on Arch/CachyOS) — already installed on the target machine

## Install

```sh
./install.sh
# then place it on the desktop:
qdbus6 org.kde.plasmashell /PlasmaShell org.kde.PlasmaShell.evaluateScript "$(cat place-on-desktop.js)"
# ...or right-click desktop -> Add or Manage Widgets -> "PC Stats Dashboard"
```

> **Sizing note:** Plasma gives newly added desktop widgets a default size
> (592×512 on a 1080p screen), which is workable but not ideal. For the
> intended layout, drag the widget's resize handle (bottom-right corner in
> edit mode) to roughly **400×690**, or move it to the top-right corner of
> the screen. The widget is fully resizable — the CPU sparkline stretches
> with height and everything else holds its size.

To uninstall:

```sh
kpackagetool6 --type=Plasma/Applet -r org.pcstats.dashboard
```

## How it works

```
contents/scripts/stats.py   sampler: one shot per poll, prints one line of JSON.
                            CPU / network / disk are deltas against the counters
                            the previous run saved in $XDG_RUNTIME_DIR, so they
                            cover the whole refresh interval with no sleeping
                            (first run falls back to a ~0.35 s sample).
contents/ui/main.qml        PlasmoidItem (NoBackground, custom dark card).
                            Polls the sampler via the executable data engine
                            (org.kde.plasma.plasma5support), keeps a 60-sample
                            CPU history for the sparkline.
contents/config/            KConfig schema (interval, temp unit, show top processes)
contents/ui/config/         Settings page
```

The sampler is fully testable headlessly:

```sh
python3 contents/scripts/stats.py | python3 -m json.tool
```

## Tweaking the look

Colours, fonts (`Noto Sans` + `Hack` for readings) and sizes live at the top
of `contents/ui/main.qml` (`colCpu`, `colMem`, …). The card gradient is in the
`fullRepresentation` background rectangle. Resize the widget freely on the
desktop — the sparkline stretches, the rest of the layout holds.
