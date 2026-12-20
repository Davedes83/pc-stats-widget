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
        ? i18nc("CPU and memory usage", "CPU %1% · Memory %2%",
                Math.round(root.stats.cpu_percent || 0),
                Math.round((root.stats.mem || {}).percent || 0))
        : i18n("Collecting statistics…")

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
            return "—";
        const units = ["B", "KiB", "MiB", "GiB", "TiB"];
        let v = Number(bytes), i = 0;
        while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
        return (i === 0 ? Math.round(v) : v.toFixed(1)) + " " + units[i];
    }

    function fmtRate(bps) {
        if (bps === null || bps === undefined)
            return "0 B/s";
        // binary units, matching fmtBytes (values are divided by 1024)
        const units = ["B/s", "KiB/s", "MiB/s", "GiB/s"];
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
        if (!mhz) return "—";
        return mhz >= 1000 ? (mhz / 1000).toFixed(2).replace(/\.?0+$/, "") + " GHz"
                           : Math.round(mhz) + " MHz";
    }

    function fmtTemp(celsius) {
        if (celsius === null || celsius === undefined) return "—";
        const v = root.tempUnit === "F" ? celsius * 9 / 5 + 32 : celsius;
        return Math.round(v) + "°";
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

    function diskColor(pct) {
        if (pct >= 90) return root.colBad;
        if (pct >= 80) return root.colWarn;
        return root.colGood;
    }

    // Breeze ships battery-000 … battery-100 (step 10), plus -charging
    function batteryIcon(bat) {
        if (!bat) return "battery-missing";
        const step = Math.min(100, Math.max(0, Math.round((bat.percent || 0) / 10) * 10));
        const name = "battery-" + ("00" + step).slice(-3);
        return bat.plugged ? name + "-charging" : name;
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
    // Shell-quoted, URL-decoded path to the sampler (safe with spaces).
    readonly property string sampleCmd: {
        const path = decodeURIComponent(
            Qt.resolvedUrl("../scripts/stats.py").toString().replace(/^file:\/\//, ""));
        return "python3 '" + path.replace(/'/g, "'\\''") + "'";
    }
    property double fetchStarted: 0

    function poll() {
        if (root.fetching)
            return;
        root.fetching = true;
        root.fetchStarted = Date.now();
        try {
            // For the executable engine the source name IS the command:
            // connecting the source runs it and delivers stdout/stderr.
            executor.connectSource(root.sampleCmd);
        } catch (e) {
            root.fetching = false;
            console.warn("PC Stats: poll failed:", e);
        }
    }

    // Plasmoid.openSystemMonitor() only exists in KDE's own (C++) System
    // Monitor applet, so a QML-only widget has to launch the app itself.
    function openSystemMonitor() {
        launcher.connectSource("kstart plasma-systemmonitor");
    }

    Plasma5Support.DataSource {
        id: launcher
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => launcher.disconnectSource(sourceName)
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

    // Never let a hung poll wedge the widget.  The source must be
    // disconnected too: while it stays connected, connectSource() with
    // the same command is a no-op and no further polls would ever run.
    Timer {
        interval: 1000
        running: root.fetching
        repeat: true
        onTriggered: {
            if (Date.now() - root.fetchStarted < 8000)
                return;
            console.warn("PC Stats: sampler timed out, retrying");
            executor.connectedSources.slice().forEach(s => executor.disconnectSource(s));
            root.fetching = false;
        }
    }

    Component.onCompleted: root.poll()

    Plasmoid.contextualActions: [
        PlasmaCore.Action {
            text: i18n("Open System Monitor…")
            icon.name: "utilities-system-monitor"
            onTriggered: root.openSystemMonitor()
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
        color: "#10FFFFFF"
    }

    component Sparkline: Canvas {
        property var values: []
        property color line: root.colCpu
        Layout.fillWidth: true
        Layout.preferredHeight: 44
        Layout.minimumHeight: 34
        onValuesChanged: requestPaint()
        onPaint: {
            const ctx = getContext("2d");
            ctx.resetTransform();
            ctx.clearRect(0, 0, width, height);
            // gridlines at 25 / 50 / 75%
            ctx.strokeStyle = "rgba(255,255,255,0.06)";
            ctx.lineWidth = 1;
            for (let g = 1; g <= 3; g++) {
                const y = height - (height * g / 4);
                ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(width, y); ctx.stroke();
            }
            if (!values || values.length < 2)
                return;
            const stepX = width / 59; // fixed window: history is last 60 samples
            const pts = values.map((v, i) => {
                const x = width - (values.length - 1 - i) * stepX;
                const y = height - Math.max(0, Math.min(100, v)) / 100 * (height - 4) - 2;
                return [x, y];
            });
            // filled area
            const grad = ctx.createLinearGradient(0, 0, 0, height);
            grad.addColorStop(0, Qt.rgba(line.r, line.g, line.b, 0.38));
            grad.addColorStop(1, Qt.rgba(line.r, line.g, line.b, 0.02));
            ctx.beginPath();
            ctx.moveTo(pts[0][0], height);
            pts.forEach(p => ctx.lineTo(p[0], p[1]));
            ctx.lineTo(pts[pts.length - 1][0], height);
            ctx.closePath();
            ctx.fillStyle = grad;
            ctx.fill();
            // line
            ctx.beginPath();
            pts.forEach((p, i) => i === 0 ? ctx.moveTo(p[0], p[1]) : ctx.lineTo(p[0], p[1]));
            ctx.strokeStyle = line;
            ctx.lineWidth = 1.6;
            ctx.stroke();
            // last point dot
            const last = pts[pts.length - 1];
            ctx.beginPath();
            ctx.arc(last[0], last[1], 2.6, 0, Math.PI * 2);
            ctx.fillStyle = line;
            ctx.fill();
        }
    }

    component SectionHead: RowLayout {
        property string icon: ""
        property string title: ""
        property string rightText: ""
        property color rightColor: root.colText
        property string rightFont: root.monoFont
        spacing: 7
        Kirigami.Icon {
            source: parent.icon
            implicitWidth: 16
            implicitHeight: 16
            visible: parent.icon !== ""
        }
        Label {
            text: parent.title
            font.pixelSize: 11
            color: root.colText
        }
        Item { Layout.fillWidth: true }
        MonoText {
            text: parent.rightText
            font.family: parent.rightFont
            font.pixelSize: 12
            font.bold: true
            color: parent.rightColor
            visible: parent.rightText !== ""
        }
    }

    component TempChip: Rectangle {
        property string label: ""
        property string value: "—"
        property color valueColor: root.colText
        Layout.fillWidth: true
        implicitHeight: 48
        radius: 10
        color: "#07FFFFFF"
        border.color: "#10FFFFFF"
        border.width: 1
        ColumnLayout {
            anchors.fill: parent
            anchors.margins: 7
            spacing: 2
            Label {
                Layout.alignment: Qt.AlignHCenter
                text: parent.parent.label
            }
            MonoText {
                Layout.alignment: Qt.AlignHCenter
                text: parent.parent.value
                font.pixelSize: 14
                font.bold: true
                color: parent.parent.valueColor
            }
        }
    }

    // ============================================================= dashboard
    fullRepresentation: Item {
        id: dash
        implicitWidth: 392
        implicitHeight: 598
        Layout.minimumWidth: 340
        Layout.minimumHeight: 500
        Layout.preferredWidth: 392
        Layout.preferredHeight: 598

        // ---- card background
        Rectangle {
            id: card
            anchors.fill: parent
            radius: 18
            clip: true
            gradient: Gradient {
                GradientStop { position: 0.0; color: "#F21B2029" }
                GradientStop { position: 0.55; color: "#F2141822" }
                GradientStop { position: 1.0; color: "#F510131A" }
            }
            border.color: "#3A4358"
            border.width: 1
        }

        ColumnLayout {
            anchors.fill: parent
            anchors.margins: 16
            spacing: 8
            clip: true // content must never paint outside the card margins

            // ---------- header
            RowLayout {
                Layout.fillWidth: true
                spacing: 10
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 1
                    RowLayout {
                        spacing: 6
                        Rectangle {
                            Layout.preferredWidth: 7
                            Layout.preferredHeight: 7
                            radius: 3.5
                            color: root.colGood
                            SequentialAnimation on opacity {
                                loops: Animation.Infinite
                                NumberAnimation { to: 0.35; duration: 900 }
                                NumberAnimation { to: 1.0; duration: 900 }
                            }
                        }
                        Label { text: i18n("SYSTEM MONITOR") }
                    }
                    Text {
                        Layout.fillWidth: true
                        text: (root.stats.host || "PC Stats")
                        font.family: root.uiFont
                        font.pixelSize: 17
                        font.bold: true
                        color: root.colText
                        elide: Text.ElideRight
                    }
                    SubText {
                        Layout.fillWidth: true
                        text: ((root.stats.cpu_model || "") + "  ·  "
                               + root.fmtUptime(root.stats.uptime_sec || 0) + " up")
                        elide: Text.ElideRight
                    }
                }
                ColumnLayout {
                    spacing: 0
                    Label {
                        Layout.alignment: Qt.AlignRight
                        text: i18n("LOAD AVG")
                    }
                    MonoText {
                        Layout.alignment: Qt.AlignRight
                        text: (((root.stats.load || [0])[0]) || 0).toFixed(2)
                        font.pixelSize: 15
                        font.bold: true
                    }
                    MonoText {
                        Layout.alignment: Qt.AlignRight
                        text: (((root.stats.load || [0,0,0])[1] || 0).toFixed(2) + " · "
                               + (((root.stats.load || [0,0,0])[2] || 0).toFixed(2)) + "  5m · 15m")
                        font.pixelSize: 9
                        color: root.colFaint
                    }
                }
            }

            Divider {}

            // ---------- CPU
            ColumnLayout {
                Layout.fillWidth: true
                spacing: 7
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 7
                    Kirigami.Icon { source: "cpu"; implicitWidth: 16; implicitHeight: 16 }
                    Label { text: i18n("CPU"); font.pixelSize: 11; color: root.colText }
                    MonoText {
                        Layout.fillWidth: true
                        text: root.stats.cpu_model || ""
                        font.pixelSize: 10
                        color: root.colFaint
                        elide: Text.ElideRight
                    }
                    ColumnLayout {
                        spacing: 0
                        MonoText {
                            Layout.alignment: Qt.AlignRight
                            text: Math.round(root.stats.cpu_percent || 0) + "%"
                            font.pixelSize: 19
                            font.bold: true
                            color: root.loadColor(root.stats.cpu_percent || 0)
                        }
                        MonoText {
                            Layout.alignment: Qt.AlignRight
                            text: root.fmtFreq((root.stats.cpu_freq || {}).current)
                            font.pixelSize: 9
                            color: root.colFaint
                        }
                    }
                }

                Sparkline {
                    id: cpuGraph
                    line: root.colCpu
                    values: root.cpuHistory
                }

                GridLayout {
                    Layout.fillWidth: true
                    columns: 4
                    columnSpacing: 12
                    rowSpacing: 5
                    Repeater {
                        model: root.cpuDisplay.length ? root.cpuDisplay : (root.stats.cpu_percpu || [])
                        delegate: RowLayout {
                            required property int index
                            required property real modelData
                            spacing: 5
                            MonoText {
                                text: index
                                font.pixelSize: 8
                                color: root.colFaint
                                Layout.preferredWidth: 12
                            }
                            Bar {
                                Layout.fillWidth: true
                                pct: modelData
                                fill: root.loadColor(modelData)
                                barHeight: 5
                            }
                            MonoText {
                                text: Math.round(modelData) + "%"
                                font.pixelSize: 9
                                color: root.colSubtle
                                Layout.preferredWidth: 28
                                horizontalAlignment: Text.AlignRight
                            }
                        }
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 16
                    RowLayout {
                        spacing: 6
                        Label { text: i18n("PACKAGE") }
                        MonoText {
                            text: root.fmtTemp((root.stats.temps || {}).cpu_package)
                            font.pixelSize: 12
                            font.bold: true
                            color: root.tempColor((root.stats.temps || {}).cpu_package)
                        }
                    }
                    RowLayout {
                        spacing: 6
                        Label { text: i18n("FREQ") }
                        MonoText {
                            text: root.fmtFreq((root.stats.cpu_freq || {}).current)
                                  + " / " + root.fmtFreq((root.stats.cpu_freq || {}).max)
                            font.pixelSize: 12
                            font.bold: true
                        }
                    }
                    RowLayout {
                        spacing: 6
                        Label { text: i18n("THREADS") }
                        MonoText {
                            text: ((root.stats.cpu_physical || "–") + "C / "
                                   + (root.stats.cpu_logical || "–") + "T")
                            font.pixelSize: 12
                            font.bold: true
                        }
                    }
                    Item { Layout.fillWidth: true }
                }
            }

            Divider {}

            // ---------- memory
            ColumnLayout {
                Layout.fillWidth: true
                spacing: 7
                SectionHead {
                    Layout.fillWidth: true
                    icon: "memory"
                    title: i18n("MEMORY")
                    rightColor: root.colMem
                    rightText: root.fmtBytes((root.stats.mem || {}).used)
                               + " / " + root.fmtBytes((root.stats.mem || {}).total)
                }
                Item {
                    Layout.fillWidth: true
                    implicitHeight: 8
                    clip: true
                    Rectangle {
                        anchors.fill: parent
                        radius: 4
                        color: "#14FFFFFF"
                    }
                    Rectangle {
                        anchors.left: parent.left
                        anchors.top: parent.top
                        anchors.bottom: parent.bottom
                        width: Math.max(0, Math.min(1, ((root.stats.mem || {}).percent || 0) / 100)) * parent.width
                        radius: 4
                        color: root.colMem
                    }
                    Rectangle {
                        anchors.top: parent.top
                        anchors.bottom: parent.bottom
                        x: Math.max(0, Math.min(1, ((root.stats.mem || {}).percent || 0) / 100)) * parent.width
                        // Cap the cached segment so used + cached can never
                        // exceed the track (they can sum to >100% in psutil
                        // figures); clip on the parent is the safety net.
                        width: Math.max(0, Math.min(
                                1 - Math.max(0, Math.min(1, ((root.stats.mem || {}).percent || 0) / 100)),
                                ((((root.stats.mem || {}).cached || 0)
                                + ((root.stats.mem || {}).buffers || 0))
                                / Math.max(1, (root.stats.mem || {}).total || 1)))) * parent.width
                        color: Qt.rgba(0.65, 0.55, 0.98, 0.28)
                    }
                }
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 14
                    SubText {
                        text: i18n("Cached %1", root.fmtBytes((root.stats.mem || {}).cached))
                        font.pixelSize: 10
                    }
                    SubText {
                        text: i18n("Shared %1", root.fmtBytes((root.stats.mem || {}).shared))
                        font.pixelSize: 10
                    }
                    SubText {
                        text: i18n("Swap %1 / %2",
                                   root.fmtBytes((root.stats.swap || {}).used),
                                   root.fmtBytes((root.stats.swap || {}).total))
                        font.pixelSize: 10
                        color: ((root.stats.swap || {}).used || 0) > 0 ? root.colWarn : root.colSubtle
                    }
                    Item { Layout.fillWidth: true }
                    MonoText {
                        text: Math.round((root.stats.mem || {}).percent || 0) + "%"
                        font.pixelSize: 11
                        font.bold: true
                        color: root.colMem
                    }
                }
            }

            Divider {}

            // ---------- storage + network tiles
            RowLayout {
                Layout.fillWidth: true
                spacing: 10

                Rectangle {
                    Layout.fillWidth: true
                    implicitHeight: 92
                    radius: 12
                    color: "#07FFFFFF"
                    border.color: "#10FFFFFF"
                    border.width: 1
                    ColumnLayout {
                        anchors.fill: parent
                        anchors.margins: 11
                        spacing: 5
                        SectionHead {
                            Layout.fillWidth: true
                            icon: "drive-harddisk"
                            title: i18n("STORAGE")
                            rightText: root.fmtTemp((root.stats.temps || {}).nvme)
                            rightColor: root.tempColor((root.stats.temps || {}).nvme)
                        }
                        RowLayout {
                            spacing: 5
                            MonoText {
                                text: root.fmtBytes((root.stats.disk || {}).used)
                                font.pixelSize: 15
                                font.bold: true
                            }
                            MonoText {
                                text: "/ " + root.fmtBytes((root.stats.disk || {}).total)
                                font.pixelSize: 10
                                color: root.colFaint
                            }
                            Item { Layout.fillWidth: true }
                            MonoText {
                                text: Math.round((root.stats.disk || {}).percent || 0) + "%"
                                font.pixelSize: 11
                                font.bold: true
                                color: root.diskColor((root.stats.disk || {}).percent || 0)
                            }
                        }
                        Bar {
                            Layout.fillWidth: true
                            pct: (root.stats.disk || {}).percent || 0
                            fill: root.diskColor((root.stats.disk || {}).percent || 0)
                        }
                        MonoText {
                            Layout.fillWidth: true
                            text: "R " + root.fmtRate((root.stats.disk || {}).read_bps)
                                  + "  ·  W " + root.fmtRate((root.stats.disk || {}).write_bps)
                            font.pixelSize: 10
                            color: root.colSubtle
                            elide: Text.ElideRight
                        }
                    }
                }

                Rectangle {
                    Layout.fillWidth: true
                    implicitHeight: 92
                    radius: 12
                    color: "#07FFFFFF"
                    border.color: "#10FFFFFF"
                    border.width: 1
                    ColumnLayout {
                        anchors.fill: parent
                        anchors.margins: 11
                        spacing: 5
                        SectionHead {
                            Layout.fillWidth: true
                            // predictable names: wlan0 / wlp2s0 = Wi-Fi
                            icon: ((root.stats.net || {}).iface || "").startsWith("w")
                                  ? "network-wireless" : "network-wired"
                            title: i18n("NETWORK")
                            rightText: (root.stats.net || {}).iface || ""
                            rightColor: root.colSubtle
                        }
                        RowLayout {
                            spacing: 10
                            RowLayout {
                                spacing: 4
                                Text {
                                    text: "↓"
                                    font.family: root.uiFont
                                    font.pixelSize: 14
                                    font.bold: true
                                    color: root.colGood
                                }
                                MonoText {
                                    text: root.fmtRate((root.stats.net || {}).down_bps)
                                    font.pixelSize: 13
                                    font.bold: true
                                }
                            }
                            RowLayout {
                                spacing: 4
                                Text {
                                    text: "↑"
                                    font.family: root.uiFont
                                    font.pixelSize: 14
                                    font.bold: true
                                    color: root.colCpu
                                }
                                MonoText {
                                    text: root.fmtRate((root.stats.net || {}).up_bps)
                                    font.pixelSize: 13
                                    font.bold: true
                                }
                            }
                        }
                        MonoText {
                            Layout.fillWidth: true
                            text: "In " + root.fmtBytes((root.stats.net || {}).down_total)
                                  + " · Out " + root.fmtBytes((root.stats.net || {}).up_total)
                            font.pixelSize: 10
                            color: root.colSubtle
                            elide: Text.ElideRight
                        }
                    }
                }
            }

            // ---------- thermals
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                TempChip {
                    label: i18n("CPU")
                    value: root.fmtTemp((root.stats.temps || {}).cpu_package)
                    valueColor: root.tempColor((root.stats.temps || {}).cpu_package)
                }
                TempChip {
                    label: i18n("PCH")
                    value: root.fmtTemp((root.stats.temps || {}).pch)
                    valueColor: root.tempColor((root.stats.temps || {}).pch)
                }
                TempChip {
                    label: i18n("NVME")
                    value: root.fmtTemp((root.stats.temps || {}).nvme)
                    valueColor: root.tempColor((root.stats.temps || {}).nvme)
                }
                TempChip {
                    label: i18n("FAN")
                    value: (root.stats.fan_rpm === null || root.stats.fan_rpm === undefined)
                           ? "—"
                           : (root.stats.fan_rpm === 0 ? "Off"
                                                       : root.stats.fan_rpm.toLocaleString() + " rpm")
                    valueColor: root.colText
                }
            }

            // ---------- battery
            RowLayout {
                Layout.fillWidth: true
                spacing: 9
                visible: root.stats.battery !== null && root.stats.battery !== undefined
                Kirigami.Icon {
                    source: root.batteryIcon(root.stats.battery)
                    implicitWidth: 18
                    implicitHeight: 18
                }
                Label { text: i18n("BATTERY"); font.pixelSize: 11; color: root.colText }
                Bar {
                    Layout.fillWidth: true
                    pct: (root.stats.battery || {}).percent || 0
                    fill: ((root.stats.battery || {}).percent || 0) < 20 ? root.colBad
                        : ((root.stats.battery || {}).percent || 0) < 50 ? root.colWarn
                        : root.colGood
                }
                MonoText {
                    text: ((root.stats.battery || {}).percent || 0) + "%"
                          + (((root.stats.battery || {}).plugged)
                             ? (((root.stats.battery || {}).percent || 0) >= 100 ? " · Full" : " · Charging")
                             : " " + root.fmtDuration((root.stats.battery || {}).secsleft))
                    font.pixelSize: 11
                    font.bold: true
                    color: root.colText
                }
            }

            // ---------- top processes
            ColumnLayout {
                Layout.fillWidth: true
                spacing: 5
                visible: root.showProcesses
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 7
                    Kirigami.Icon { source: "utilities-system-monitor"; implicitWidth: 15; implicitHeight: 15 }
                    Label { text: i18n("TOP BY MEMORY"); font.pixelSize: 11; color: root.colText }
                }
                Repeater {
                    model: root.topDisplay.length ? root.topDisplay : (root.stats.top || [])
                    delegate: RowLayout {
                        required property var modelData
                        Layout.fillWidth: true
                        spacing: 8
                        MonoText {
                            text: modelData.name
                            font.pixelSize: 11
                            color: "#D6DBE5"
                            Layout.preferredWidth: 104
                            elide: Text.ElideRight
                        }
                        Bar {
                            Layout.fillWidth: true
                            pct: Math.min(100, modelData.mem_percent * 3)
                            fill: "#7C8DB0"
                            barHeight: 5
                        }
                        MonoText {
                            text: modelData.mem_percent.toFixed(1) + "%"
                            font.pixelSize: 10
                            color: root.colSubtle
                            Layout.preferredWidth: 42
                            horizontalAlignment: Text.AlignRight
                        }
                        MonoText {
                            text: root.fmtBytes(modelData.rss)
                            font.pixelSize: 10
                            color: root.colFaint
                            Layout.preferredWidth: 56
                            horizontalAlignment: Text.AlignRight
                        }
                    }
                }
            }

            Item { Layout.fillHeight: true }

            Divider {}

            // ---------- footer
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                MonoText {
                    Layout.fillWidth: true
                    text: "Linux " + (root.stats.kernel || "")
                    font.pixelSize: 9
                    color: root.colFaint
                    elide: Text.ElideRight
                }
                MonoText {
                    text: root.ready
                          ? Qt.formatTime(new Date((root.stats.ts || 0) * 1000), "hh:mm:ss")
                          : "—"
                    font.pixelSize: 9
                    color: root.colFaint
                }
                Text {
                    text: i18n("System Monitor ↗")
                    font.family: root.uiFont
                    font.pixelSize: 10
                    font.bold: true
                    color: root.colCpu
                    MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.openSystemMonitor()
                    }
                }
            }
        }

        // ---- loading overlay
        ColumnLayout {
            anchors.centerIn: parent
            spacing: 10
            visible: !root.ready
            Kirigami.Icon {
                Layout.alignment: Qt.AlignCenter
                source: "utilities-system-monitor"
                implicitWidth: 36
                implicitHeight: 36
                SequentialAnimation on opacity {
                    loops: Animation.Infinite
                    NumberAnimation { to: 0.3; duration: 700 }
                    NumberAnimation { to: 1.0; duration: 700 }
                }
            }
            SubText {
                Layout.alignment: Qt.AlignCenter
                text: i18n("Collecting statistics…")
            }
        }
    }
}
