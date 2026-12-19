/*
 * PC Stats Dashboard (org.pcstats.dashboard)
 *
 * A professional desktop system-monitor plasmoid for Plasma 6.
 * All readings come from contents/scripts/stats.py (python3 + psutil),
 * polled through the executable data engine, rendered as JSON here.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasma5support as Plasma5Support
import org.kde.plasma.plasmoid

PlasmoidItem {
    id: root

    Plasmoid.backgroundHints: PlasmaCore.Types.NoBackground
    Plasmoid.title: i18n("PC Stats")
    toolTipSubText: root.ready
        ? i18nc("CPU and memory usage", "CPU %1% \u00b7 Memory %2%",
                Math.round(root.stats.cpu_percent || 0),
                Math.round((root.stats.mem || {}).percent || 0))
        : i18n("Collecting statistics\u2026")

    // ------------------------------------------------------------- state
    property var stats: ({})
    property bool ready: false
    property bool fetching: false
    property var cpuHistory: []
    // Smoothed copies used ONLY for bars, so they drift gently instead of
    // jumping to the raw value on every poll (see updateSmoothed()).
    property var cpuDisplay: []
    property var topDisplay: []

    readonly property int refreshSecs: Math.max(1, Plasmoid.configuration.interval || 2)
    readonly property string tempUnit: Plasmoid.configuration.tempUnit || "C"
    readonly property bool showProcesses: Plasmoid.configuration.showProcesses !== false

    // ------------------------------------------------------------- palette / fonts
    readonly property string uiFont: "Noto Sans"
    readonly property string monoFont: "Hack"
    readonly property color colText: "#F2F4F8"
    readonly property color colSubtle: "#9AA3B4"
    readonly property color colFaint: "#6E7787"
    readonly property color colCpu: "#38BDF8"
    readonly property color colMem: "#A78BFA"
    readonly property color colGood: "#34D399"
    readonly property color colWarn: "#FBBF24"
    readonly property color colBad: "#F87171"

    // ------------------------------------------------------------- formatting
    function fmtBytes(bytes) {
        if (bytes === null || bytes === undefined || bytes < 0)
            return "\u2014";
        const units = ["B", "KiB", "MiB", "GiB", "TiB"];
        let v = Number(bytes), i = 0;
        while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
        return (i === 0 ? Math.round(v) : v.toFixed(1)) + " " + units[i];
    }

    function fmtRate(bps) {
        if (bps === null || bps === undefined)
            return "0 B/s";
        const units = ["B/s", "KB/s", "MB/s", "GB/s"];
        let v = Number(bps), i = 0;
        while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
        return (i === 0 ? Math.round(v) : v.toFixed(1)) + " " + units[i];
    }

    function fmtUptime(sec) {
        if (!sec || sec < 0) return "0m";
        const d = Math.floor(sec / 86400), h = Math.floor(sec % 86400 / 3600),
              m = Math.floor(sec % 3600 / 60);
        if (d > 0) return d + "d " + h + "h";
        if (h > 0) return h + "h " + m + "m";
        return m + "m";
    }

    function fmtDuration(sec) {
        if (!sec || sec <= 0) return "";
        const h = Math.floor(sec / 3600), m = Math.floor(sec % 3600 / 60);
        return h > 0 ? "~" + h + "h " + m + "m left" : "~" + m + "m left";
    }

    function fmtFreq(mhz) {
        if (!mhz) return "\u2014";
        return mhz >= 1000 ? (mhz / 1000).toFixed(2).replace(/\.?0+$/, "") + " GHz"
                           : Math.round(mhz) + " MHz";
    }

    function fmtTemp(celsius) {
        if (celsius === null || celsius === undefined) return "\u2014";
        const v = root.tempUnit === "F" ? celsius * 9 / 5 + 32 : celsius;
        return Math.round(v) + "\u00b0";
    }

    function tempColor(celsius) {
        if (celsius === null || celsius === undefined) return root.colSubtle;
        if (celsius >= 85) return root.colBad;
        if (celsius >= 70) return root.colWarn;
        return root.colText;
    }

    function loadColor(pct) {
        if (pct >= 85) return root.colBad;
        if (pct >= 60) return root.colWarn;
        return root.colCpu;
    }

    // Exponential smoothing for anything drawn as a bar, plus sticky
    // ordering for the process list: a row only swaps places when the
    // process below it is >15% larger, so near-equal processes don't
    // constantly trade rows and make the bars jump around.
    function updateSmoothed(d) {
        const prevCpu = root.cpuDisplay;
        const srcCpu = d.cpu_percpu || [];
        const outCpu = [];
        for (let i = 0; i < srcCpu.length; i++) {
            const prev = prevCpu[i];
            outCpu.push(prev === undefined ? srcCpu[i]
                                          : prev + (srcCpu[i] - prev) * 0.35);
        }
        root.cpuDisplay = outCpu;

        const byName = {};
        (d.top || []).forEach(function (p) { byName[p.name] = p; });
        const rows = [];
        root.topDisplay.forEach(function (p) {
            const n = byName[p.name];
            if (n) {
                rows.push({
                    "name": n.name,
                    "mem_percent": p.mem_percent + (n.mem_percent - p.mem_percent) * 0.4,
                    "rss": Math.round(p.rss + (n.rss - p.rss) * 0.4)
                });
                delete byName[p.name];
            }
        });
        Object.keys(byName)
            .map(function (k) { return byName[k]; })
            .sort(function (a, b) { return b.rss - a.rss; })
            .forEach(function (n) {
                rows.push({ "name": n.name, "mem_percent": n.mem_percent, "rss": n.rss });
            });
        const top4 = rows.slice(0, 4);
        let swapped = true;
        while (swapped) {
            swapped = false;
            for (let i = 0; i < top4.length - 1; i++) {
                if (top4[i + 1].rss > top4[i].rss * 1.15) {
                    const t = top4[i];
                    top4[i] = top4[i + 1];
                    top4[i + 1] = t;
                    swapped = true;
                }
            }
        }
        root.topDisplay = top4;
    }

    // ------------------------------------------------------------- polling
    function scriptPath() {
        return Qt.resolvedUrl("../scripts/stats.py").toString().replace(/^file:\/\//, "");
    }

    function poll() {
        if (root.fetching)
            return;
        root.fetching = true;
        try {
            // For the executable engine the source name IS the command:
            // connecting the source runs it and delivers stdout/stderr.
            executor.connectSource("python3 " + root.scriptPath());
        } catch (e) {
            root.fetching = false;
            console.warn("PC Stats: poll failed:", e);
        }
    }

    Plasma5Support.DataSource {
        id: executor
        engine: "executable"
        connectedSources: []

        onNewData: (sourceName, data) => {
            root.fetching = false;
            executor.disconnectSource(sourceName);
            const raw = (data["stdout"] || "").toString();
            const lines = raw.split("\n").filter(s => s.trim().indexOf("{") === 0);
            if (lines.length === 0) {
                if (data["stderr"])
                    console.warn("PC Stats:", data["stderr"]);
                return;
            }
            try {
                const d = JSON.parse(lines[lines.length - 1]);
                if (d.error) {
                    console.warn("PC Stats:", d.error);
                    return;
                }
                root.stats = d;
                root.ready = true;
                root.updateSmoothed(d);
                root.cpuHistory.push(Number(d.cpu_percent || 0));
                if (root.cpuHistory.length > 60)
                    root.cpuHistory.shift();
                root.cpuHistory = root.cpuHistory.slice(); // new ref -> repaint
            } catch (e) {
                console.warn("PC Stats: bad JSON:", e);
            }
        }
    }

    Timer {
        interval: root.refreshSecs * 1000
        running: true
        repeat: true
        onTriggered: root.poll()
    }

    // Never let a lost poll wedge the widget: if no data arrives within
    // 6 s, clear the flag so the next tick can retry.
    Timer {
        interval: 6000
        running: true
        repeat: true
        onTriggered: if (root.fetching) root.fetching = false
    }

    Component.onCompleted: root.poll()

    Plasmoid.contextualActions: [
        PlasmaCore.Action {
            text: i18n("Open System Monitor\u2026")
            icon.name: "utilities-system-monitor"
            onTriggered: Plasmoid.openSystemMonitor()
        }
    ]

    // ============================================================= components
    component Label: Text {
        font.family: root.uiFont
        font.pixelSize: 9
        font.bold: true
        color: root.colFaint
        text: ""
    }

    component SubText: Text {
        font.family: root.uiFont
        font.pixelSize: 10
        color: root.colSubtle
        text: ""
    }

    component MonoText: Text {
        font.family: root.monoFont
        color: root.colText
        text: ""
    }

    component Bar: Rectangle {
        property real pct: 0
        property color fill: root.colCpu
        property real barHeight: 6
        implicitWidth: 40
        implicitHeight: barHeight
        radius: barHeight / 2
        color: "#14FFFFFF"
        clip: true
        Rectangle {
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: parent.ratio * parent.width
            radius: parent.radius
            color: parent.fill
            // No Behavior animation here on purpose: bars are fed
            // smoothed values (updateSmoothed), so they settle gently
            // instead of sliding/jumping on every poll.
        }
        property real ratio: Math.max(0, Math.min(1, pct / 100))
    }

    component Divider: Rectangle {
        Layout.fillWidth: true
        implicitHeight: 1
        color: Qt.alpha(root.colText, 0.1)
    }

    // ----------------------------------------------------------- layout
    Rectangle {
        id: fullRepresentation
        anchors.fill: parent
        radius: Kirigami.Units.mediumSpacing
        // Dark glass card
        color: Qt.rgba(0.04, 0.05, 0.08, 0.92)
        border.color: Qt.alpha(root.colText, 0.08)
        border.width: 1

        ColumnLayout {
            anchors.fill: parent
            anchors.margins: Kirigami.Units.smallSpacing
            spacing: Kirigami.Units.smallSpacing

            // ============ HEADER ============
            RowLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                Rectangle {
                    Layout.alignment: Qt.AlignVCenter
                    implicitWidth: Kirigami.Units.gridUnit * 5.5
                    implicitHeight: Kirigami.Units.gridUnit * 5.5
                    radius: Kirigami.Units.smallSpacing
                    color: Qt.alpha(root.colCpu, 0.15)
                    border.color: Qt.alpha(root.colCpu, 0.3)
                    border.width: 1

                    Kirigami.Icon {
                        anchors.centerIn: parent
                        source: "utilities-system-monitor"
                        color: root.colCpu
                        implicitWidth: Kirigami.Units.iconSizes.smallMedium
                        implicitHeight: Kirigami.Units.iconSizes.smallMedium
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0

                    RowLayout {
                        Layout.fillWidth: true
                        PlasmaComponents3.Label {
                            Layout.fillWidth: true
                            text: root.stats.host || i18n("Unknown")
                            font.family: root.uiFont
                            font.bold: true
                            font.pixelSize: 13
                            color: root.colText
                            elide: Text.ElideRight
                        }
                        PlasmaComponents3.Label {
                            text: root.stats.gpu_name || ""
                            font.family: root.uiFont
                            font.pixelSize: 10
                            color: root.colSubtle
                            elide: Text.ElideRight
                        }
                    }

                    PlasmaComponents3.Label {
                        Layout.fillWidth: true
                        text: root.stats.cpu_model || ""
                        font.family: root.uiFont
                        font.pixelSize: 10
                        color: root.colFaint
                        elide: Text.ElideRight
                    }
                }

                ColumnLayout {
                    Layout.alignment: Qt.AlignRight | Qt.AlignTop
                    spacing: 0

                    PlasmaComponents3.Label {
                        Layout.alignment: Qt.AlignRight
                        text: root.ready ? i18n("Uptime: %1", root.fmtUptime(root.stats.uptime_sec)) : i18n("Loading\u2026")
                        font.family: root.monoFont
                        font.pixelSize: 10
                        color: root.colSubtle
                    }

                    PlasmaComponents3.Label {
                        Layout.alignment: Qt.AlignRight
                        text: root.ready ? i18n("Load: %1 / %2 / %3",
                            root.stats.load[0], root.stats.load[1], root.stats.load[2]) : ""
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.colFaint
                    }
                }
            }

            Divider {}

            // ============ CPU ============
            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                RowLayout {
                    Layout.fillWidth: true
                    Label { text: i18n("CPU") }
                    PlasmaComponents3.Label {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignRight
                        text: root.ready ? i18n("%1% overall", root.stats.cpu_percent.toFixed(1)) : "\u2014"
                        font.family: root.monoFont
                        color: root.colCpu
                    }
                }

                // Sparkline + freq row
                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.mediumSpacing

                    // Sparkline (last 60 samples)
                    Item {
                        id: sparkline
                        Layout.fillWidth: true
                        Layout.preferredHeight: Kirigami.Units.gridUnit * 5
                        implicitHeight: Kirigami.Units.gridUnit * 5
                        visible: root.cpuHistory.length > 1

                        Canvas {
                            anchors.fill: parent
                            onPaint: {
                                const ctx = getContext("2d");
                                ctx.clearRect(0, 0, width, height);
                                const h = root.cpuHistory;
                                if (h.length < 2) return;
                                ctx.strokeStyle = root.colCpu;
                                ctx.lineWidth = 1.5;
                                ctx.lineCap = "round";
                                ctx.lineJoin = "round";
                                ctx.beginPath();
                                const step = width / (h.length - 1);
                                for (let i = 0; i < h.length; i++) {
                                    const x = i * step;
                                    const y = height - (h[i] / 100) * height;
                                    if (i === 0) ctx.moveTo(x, y);
                                    else ctx.lineTo(x, y);
                                }
                                ctx.stroke();

                                // fill gradient
                                const grad = ctx.createLinearGradient(0, 0, 0, height);
                                grad.addColorStop(0, Qt.rgba(0x38/255, 0xBD/255, 0xF8/255, 0.15));
                                grad.addColorStop(1, Qt.rgba(0x38/255, 0xBD/255, 0xF8/255, 0.0));
                                ctx.fillStyle = grad;
                                ctx.lineTo(width, height);
                                ctx.lineTo(0, height);
                                ctx.closePath();
                                ctx.fill();
                            }
                        }
                    }

                    // Frequency info
                    ColumnLayout {
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 18
                        spacing: 0

                        PlasmaComponents3.Label {
                            Layout.fillWidth: true
                            text: root.stats.cpu_freq ? i18n("Freq: %1 / %2 max",
                                root.fmtFreq(root.stats.cpu_freq.current), root.fmtFreq(root.stats.cpu_freq.max)) : "\u2014"
                            font.family: root.monoFont
                            font.pixelSize: 9
                            color: root.colSubtle
                        }
                        PlasmaComponents3.Label {
                            Layout.fillWidth: true
                            text: i18n("%1C / %2T", root.stats.cpu_physical, root.stats.cpu_logical)
                            font.family: root.monoFont
                            font.pixelSize: 9
                            color: root.colFaint
                        }
                    }
                }

                // Per-core bars
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 2
                    Repeater {
                        model: root.cpuDisplay
                        delegate: RowLayout {
                            Layout.fillWidth: true
                            spacing: Kirigami.Units.smallSpacing

                            PlasmaComponents3.Label {
                                Layout.preferredWidth: Kirigami.Units.gridUnit * 2.5
                                text: "C" + index
                                font.family: root.monoFont
                                font.pixelSize: 8
                                color: root.colFaint
                            }

                            Bar {
                                pct: modelData
                                fill: root.loadColor(modelData)
                                barHeight: 5
                                Layout.fillWidth: true
                            }

                            PlasmaComponents3.Label {
                                Layout.preferredWidth: Kirigami.Units.gridUnit * 3.5
                                text: modelData.toFixed(0) + "%"
                                font.family: root.monoFont
                                font.pixelSize: 8
                                color: root.loadColor(modelData)
                                horizontalAlignment: Text.AlignRight
                            }
                        }
                    }
                }

                // CPU temps row
                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing
                    visible: root.stats.temps && root.stats.temps.cpu_package !== null

                    Label { text: i18n("Package:") }
                    PlasmaComponents3.Label {
                        text: root.fmtTemp(root.stats.temps.cpu_package)
                        font.family: root.monoFont
                        color: root.tempColor(root.stats.temps.cpu_package)
                    }
                    Label { text: i18n("Cores:") }
                    PlasmaComponents3.Label {
                        text: root.stats.temps.cpu_cores.length > 0
                            ? root.stats.temps.cpu_cores.map(function(v){return root.fmtTemp(v)}).join(", ")
                            : "\u2014"
                        font.family: root.monoFont
                        font.pixelSize: 8
                        color: root.colSubtle
                    }
                }
            }

            Divider {}

            // ============ MEMORY ============
            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                RowLayout {
                    Layout.fillWidth: true
                    Label { text: i18n("Memory") }
                    PlasmaComponents3.Label {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignRight
                        text: root.stats.mem ? i18n("%1 / %2 (%3%)",
                            root.fmtBytes(root.stats.mem.used), root.fmtBytes(root.stats.mem.total), root.stats.mem.percent.toFixed(1)) : "\u2014"
                        font.family: root.monoFont
                        color: root.colMem
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    // Used bar
                    Bar {
                        pct: root.stats.mem ? root.stats.mem.percent : 0
                        fill: root.colMem
                        barHeight: 10
                        Layout.fillWidth: true
                    }

                    PlasmaComponents3.Label {
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 5
                        text: root.stats.mem ? root.stats.mem.percent.toFixed(1) + "%" : "\u2014"
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.colMem
                        horizontalAlignment: Text.AlignRight
                    }
                }

                // Cached / shared breakdown
                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.mediumSpacing
                    visible: root.stats.mem

                    PlasmaComponents3.Label {
                        text: i18n("Cached: %1", root.fmtBytes(root.stats.mem.cached))
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.colFaint
                    }
                    PlasmaComponents3.Label {
                        text: i18n("Shared: %1", root.fmtBytes(root.stats.mem.shared))
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.colFaint
                    }
                    PlasmaComponents3.Label {
                        text: i18n("Buffers: %1", root.fmtBytes(root.stats.mem.buffers))
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.colFaint
                    }
                }

                // Swap
                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing
                    visible: root.stats.swap && root.stats.swap.total > 0

                    Label { text: i18n("Swap:") }
                    Bar {
                        pct: root.stats.swap.percent
                        fill: root.stats.swap.percent > 5 ? root.colWarn : root.colGood
                        barHeight: 6
                        Layout.fillWidth: true
                    }
                    PlasmaComponents3.Label {
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 8
                        text: root.fmtBytes(root.stats.swap.used) + " / " + root.fmtBytes(root.stats.swap.total)
                            + " (" + root.stats.swap.percent.toFixed(1) + "%)"
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.stats.swap.percent > 5 ? root.colWarn : root.colGood
                    }
                }
            }

            Divider {}

            // ============ STORAGE ============
            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing
                visible: root.stats.disk

                RowLayout {
                    Layout.fillWidth: true
                    Label { text: i18n("Storage (/)") }
                    PlasmaComponents3.Label {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignRight
                        text: i18n("%1 / %2 (%3%)",
                            root.fmtBytes(root.stats.disk.used), root.fmtBytes(root.stats.disk.total), root.stats.disk.percent.toFixed(1))
                        font.family: root.monoFont
                        color: root.colText
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    Bar {
                        pct: root.stats.disk.percent
                        fill: root.colText
                        barHeight: 8
                        Layout.fillWidth: true
                    }

                    PlasmaComponents3.Label {
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 5
                        text: root.stats.disk.percent.toFixed(1) + "%"
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.colText
                        horizontalAlignment: Text.AlignRight
                    }
                }

                // IO rates + NVMe temp
                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.mediumSpacing

                    PlasmaComponents3.Label {
                        text: i18n("R: %1  W: %2",
                            root.fmtRate(root.stats.disk.read_bps), root.fmtRate(root.stats.disk.write_bps))
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.colSubtle
                    }

                    PlasmaComponents3.Label {
                        visible: root.stats.temps && root.stats.temps.nvme !== null
                        text: i18n("NVMe: %1", root.fmtTemp(root.stats.temps.nvme))
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.tempColor(root.stats.temps.nvme)
                    }
                }
            }

            Divider {}

            // ============ NETWORK ============
            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing
                visible: root.stats.net && root.stats.net.iface

                RowLayout {
                    Layout.fillWidth: true
                    Label { text: i18n("Network (%1)", root.stats.net.iface) }
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.mediumSpacing

                    PlasmaComponents3.Label {
                        text: i18n("\u2193 %1", root.fmtRate(root.stats.net.down_bps))
                        font.family: root.monoFont
                        font.pixelSize: 10
                        color: root.colGood
                    }
                    PlasmaComponents3.Label {
                        text: i18n("\u2191 %1", root.fmtRate(root.stats.net.up_bps))
                        font.family: root.monoFont
                        font.pixelSize: 10
                        color: root.colCpu
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.mediumSpacing

                    PlasmaComponents3.Label {
                        text: i18n("Total \u2193 %1", root.fmtBytes(root.stats.net.down_total))
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.colFaint
                    }
                    PlasmaComponents3.Label {
                        text: i18n("Total \u2191 %1", root.fmtBytes(root.stats.net.up_total))
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.colFaint
                    }
                }
            }

            Divider {}

            // ============ THERMALS ============
            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing
                visible: root.stats.temps &&
                       (root.stats.temps.cpu_package !== null ||
                        root.stats.temps.pch !== null ||
                        root.stats.temps.nvme !== null ||
                        root.stats.temps.wifi !== null)

                RowLayout {
                    Layout.fillWidth: true
                    Label { text: i18n("Thermals") }
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    // CPU package
                    Rectangle {
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 9
                        Layout.fillHeight: true
                        radius: Kirigami.Units.smallSpacing
                        color: Qt.alpha(root.tempColor(root.stats.temps.cpu_package), 0.15)
                        border.color: Qt.alpha(root.tempColor(root.stats.temps.cpu_package), 0.3)
                        border.width: 1

                        ColumnLayout {
                            anchors.fill: parent
                            anchors.margins: Kirigami.Units.smallSpacing
                            spacing: 0

                            PlasmaComponents3.Label {
                                Layout.fillWidth: true
                                text: i18n("CPU Pkg")
                                font.family: root.uiFont
                                font.bold: true
                                font.pixelSize: 8
                                color: root.colFaint
                                elide: Text.ElideRight
                            }
                            PlasmaComponents3.Label {
                                Layout.fillWidth: true
                                text: root.fmtTemp(root.stats.temps.cpu_package)
                                font.family: root.monoFont
                                font.pixelSize: 14
                                color: root.tempColor(root.stats.temps.cpu_package)
                            }
                        }
                    }

                    // PCH
                    Rectangle {
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 9
                        Layout.fillHeight: true
                        radius: Kirigami.Units.smallSpacing
                        color: Qt.alpha(root.tempColor(root.stats.temps.pch), 0.15)
                        border.color: Qt.alpha(root.tempColor(root.stats.temps.pch), 0.3)
                        border.width: 1
                        visible: root.stats.temps.pch !== null

                        ColumnLayout {
                            anchors.fill: parent
                            anchors.margins: Kirigami.Units.smallSpacing
                            spacing: 0

                            PlasmaComponents3.Label {
                                Layout.fillWidth: true
                                text: i18n("PCH")
                                font.family: root.uiFont
                                font.bold: true
                                font.pixelSize: 8
                                color: root.colFaint
                                elide: Text.ElideRight
                            }
                            PlasmaComponents3.Label {
                                Layout.fillWidth: true
                                text: root.fmtTemp(root.stats.temps.pch)
                                font.family: root.monoFont
                                font.pixelSize: 14
                                color: root.tempColor(root.stats.temps.pch)
                            }
                        }
                    }

                    // NVMe
                    Rectangle {
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 9
                        Layout.fillHeight: true
                        radius: Kirigami.Units.smallSpacing
                        color: Qt.alpha(root.tempColor(root.stats.temps.nvme), 0.15)
                        border.color: Qt.alpha(root.tempColor(root.stats.temps.nvme), 0.3)
                        border.width: 1
                        visible: root.stats.temps.nvme !== null

                        ColumnLayout {
                            anchors.fill: parent
                            anchors.margins: Kirigami.Units.smallSpacing
                            spacing: 0

                            PlasmaComponents3.Label {
                                Layout.fillWidth: true
                                text: i18n("NVMe")
                                font.family: root.uiFont
                                font.bold: true
                                font.pixelSize: 8
                                color: root.colFaint
                                elide: Text.ElideRight
                            }
                            PlasmaComponents3.Label {
                                Layout.fillWidth: true
                                text: root.fmtTemp(root.stats.temps.nvme)
                                font.family: root.monoFont
                                font.pixelSize: 14
                                color: root.tempColor(root.stats.temps.nvme)
                            }
                        }
                    }

                    // Fan
                    Rectangle {
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 9
                        Layout.fillHeight: true
                        radius: Kirigami.Units.smallSpacing
                        color: Qt.alpha(root.colCpu, 0.15)
                        border.color: Qt.alpha(root.colCpu, 0.3)
                        border.width: 1
                        visible: root.stats.fan_rpm !== null

                        ColumnLayout {
                            anchors.fill: parent
                            anchors.margins: Kirigami.Units.smallSpacing
                            spacing: 0

                            PlasmaComponents3.Label {
                                Layout.fillWidth: true
                                text: i18n("Fan")
                                font.family: root.uiFont
                                font.bold: true
                                font.pixelSize: 8
                                color: root.colFaint
                                elide: Text.ElideRight
                            }
                            PlasmaComponents3.Label {
                                Layout.fillWidth: true
                                text: root.stats.fan_rpm + " RPM"
                                font.family: root.monoFont
                                font.pixelSize: 14
                                color: root.colCpu
                            }
                        }
                    }
                }
            }

            Divider {}

            // ============ BATTERY ============
            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing
                visible: root.stats.battery

                RowLayout {
                    Layout.fillWidth: true
                    Label { text: i18n("Battery") }
                    PlasmaComponents3.Label {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignRight
                        text: root.stats.battery.plugged ? i18n("Charging") : i18n("Discharging")
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.stats.battery.plugged ? root.colGood : root.colSubtle
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    Bar {
                        pct: root.stats.battery.percent
                        fill: root.stats.battery.percent < 20 ? root.colBad : (root.stats.battery.percent < 50 ? root.colWarn : root.colGood)
                        barHeight: 12
                        Layout.fillWidth: true
                    }

                    PlasmaComponents3.Label {
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 6
                        text: root.stats.battery.percent + "%"
                            + (root.stats.battery.secsleft ? " " + root.fmtDuration(root.stats.battery.secsleft) : "")
                        font.family: root.monoFont
                        font.pixelSize: 9
                        color: root.stats.battery.percent < 20 ? root.colBad : (root.stats.battery.percent < 50 ? root.colWarn : root.colGood)
                        horizontalAlignment: Text.AlignRight
                    }
                }
            }

            Divider {}

            // ============ TOP PROCESSES ============
            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing
                visible: root.showProcesses && root.topDisplay.length > 0

                RowLayout {
                    Layout.fillWidth: true
                    Label { text: i18n("Top by Memory") }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 1
                    Repeater {
                        model: root.topDisplay
                        delegate: RowLayout {
                            Layout.fillWidth: true
                            spacing: Kirigami.Units.smallSpacing

                            PlasmaComponents3.Label {
                                Layout.preferredWidth: Kirigami.Units.gridUnit * 12
                                text: modelData.name
                                font.family: root.uiFont
                                font.pixelSize: 9
                                color: root.colText
                                elide: Text.ElideRight
                            }

                            Bar {
                                pct: modelData.mem_percent
                                fill: root.colMem
                                barHeight: 5
                                Layout.fillWidth: true
                            }

                            PlasmaComponents3.Label {
                                Layout.preferredWidth: Kirigami.Units.gridUnit * 6
                                text: root.fmtBytes(modelData.rss) + " (" + modelData.mem_percent.toFixed(1) + "%)"
                                font.family: root.monoFont
                                font.pixelSize: 8
                                color: root.colMem
                                horizontalAlignment: Text.AlignRight
                            }
                        }
                    }
                }
            }

            Divider {}

            // ============ FOOTER ============
            RowLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                PlasmaComponents3.Label {
                    Layout.fillWidth: true
                    text: i18n("Kernel %1 \u00b7 Updated %2",
                        root.stats.kernel || "",
                        Qt.formatTime(new Date(root.stats.ts * 1000), "hh:mm:ss"))
                    font.family: root.monoFont
                    font.pixelSize: 8
                    color: root.colFaint
                }

                PlasmaComponents3.ToolButton {
                    icon.name: "utilities-system-monitor"
                    onClicked: Plasmoid.openSystemMonitor()

                    PlasmaComponents3.ToolTip {
                        text: i18n("Open System Monitor")
                    }
                }
            }
        }
    }
}