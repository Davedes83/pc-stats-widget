// Add the PC Stats Dashboard to the first desktop containment.
// Run with:
//   qdbus6 org.kde.plasmashell /PlasmaShell org.kde.PlasmaShell.evaluateScript "$(cat place-on-desktop.js)"
//
// Idempotency: if the widget is already on this desktop, this is a no-op.
var ID = "org.pcstats.dashboard";
var existing = null;

for (var i = 0; i < desktops().length; i++) {
    var d = desktops()[i];
    var ws = d.widgets(ID);
    if (ws.length > 0) {
        existing = ws[0];
        break;
    }
}

if (!existing) {
    var desktop = desktops()[0];
    existing = desktop.addWidget(ID);
    print("PC Stats Dashboard added, id=" + existing.id);
} else {
    print("PC Stats Dashboard already present, id=" + existing.id);
}
