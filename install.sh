#!/bin/sh
# Install (or reinstall) the PC Stats Dashboard plasmoid for the current user.
set -eu

SRC="$(cd "$(dirname "$0")" && pwd)"
ID="org.pcstats.dashboard"

if kpackagetool6 --type=Plasma/Applet --list 2>/dev/null | grep -qx "$ID"; then
    echo "Removing previous installation of $ID ..."
    kpackagetool6 --type=Plasma/Applet -r "$ID" || true
fi

echo "Installing $ID from $SRC ..."
kpackagetool6 --type=Plasma/Applet -i "$SRC"
kbuildsycoca6 6>/dev/null 2>&1 || kbuildsycoca6
echo "Installed. Add it to the desktop with:"
echo "  qdbus6 org.kde.plasmashell /PlasmaShell org.kde.PlasmaShell.evaluateScript \"\$(cat place-on-desktop.js)\""
echo "or right-click the desktop -> Add or Manage Widgets -> PC Stats Dashboard."
