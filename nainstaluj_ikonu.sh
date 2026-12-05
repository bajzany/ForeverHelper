#!/bin/bash
# Jednorázově na Steam Decku (Desktop mode / Konsole) vytvoří ikonu „Aktualizovat ForeverHelper“
# na ploše a v nabídce aplikací. Ikona pak sama stáhne nejnovější addon z GitHubu.
#   curl -fsSL https://raw.githubusercontent.com/bajzany/ForeverHelper/main/nainstaluj_ikonu.sh | bash
set -euo pipefail
RAW="https://raw.githubusercontent.com/bajzany/ForeverHelper/main"
BIN="$HOME/.local/bin/aktualizuj_foreverhelper.sh"
APP="$HOME/.local/share/applications/foreverhelper-update.desktop"

mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications" "$HOME/Desktop"
# FH_SKIP_DOWNLOAD=1: skript už nahrál install z PC (scp)
[ -n "${FH_SKIP_DOWNLOAD:-}" ] || curl -fsSL -o "$BIN" "$RAW/aktualizuj_foreverhelper.sh"
chmod +x "$BIN"

cat > "$APP" <<EOF
[Desktop Entry]
Type=Application
Name=Aktualizovat ForeverHelper
Comment=Stáhne nejnovější addon ForeverHelper z GitHubu (hra musí být vypnutá)
Icon=system-software-update
Exec=konsole -e env FH_PAUSE=1 bash "$BIN"
Terminal=false
Categories=Game;
EOF
chmod +x "$APP"
cp "$APP" "$HOME/Desktop/foreverhelper-update.desktop"
chmod +x "$HOME/Desktop/foreverhelper-update.desktop"
echo "Hotovo: ikona „Aktualizovat ForeverHelper“ je na ploše a v nabídce aplikací (Hry)."
echo "Herní režim: Steam > Přidat hru > Přidat ne-steamovou hru > Aktualizovat ForeverHelper."
