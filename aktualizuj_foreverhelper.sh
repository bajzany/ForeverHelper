#!/bin/bash
# Aktualizace addonu ForeverHelper ze soukromého GitHub repozitáře – funguje z jakékoli sítě (5.12.2026).
# Steam Deck (Desktop mode / Konsole):  bash ~/aktualizuj_foreverhelper.sh
# Token (GitHub > Settings > Developer settings > Fine-grained token, jen tento repozitář, Contents: Read-only)
# ulož jednou do ~/.config/foreverhelper/token  (chmod 600). Hra musí být vypnutá.
set -euo pipefail

REPO="${FH_REPO:-bajzany/ForeverHelper}"
TOKEN_FILE="$HOME/.config/foreverhelper/token"
ADDONS="${FH_ADDONS:-$HOME/Downloads/World of Warcraft/_forever_/Interface/AddOns}"
BACKUP="$(dirname "$ADDONS")/AddOns_zaloha"

if pgrep -fi "wow\.exe|wowclassic\.exe" >/dev/null; then
  echo "Hra běží – nejdřív ji vypni (addon se za běhu hry nemění)."
  exit 1
fi
[ -d "$ADDONS" ] || { echo "Složka addonů neexistuje: $ADDONS"; exit 1; }
[ -s "$TOKEN_FILE" ] || { echo "Chybí token v $TOKEN_FILE (viz začátek skriptu)."; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "Stahuji ForeverHelper z GitHubu…"
curl -fsSL -H "Authorization: Bearer $(tr -d '[:space:]' < "$TOKEN_FILE")" \
     -H "Accept: application/vnd.github+json" \
     -o "$TMP/fh.zip" "https://api.github.com/repos/$REPO/zipball/main" \
  || { echo "Stažení selhalo (internet? platný token?)."; exit 1; }
unzip -q "$TMP/fh.zip" -d "$TMP/x"
TOP="$(find "$TMP/x" -mindepth 1 -maxdepth 1 -type d | head -1)"
SRC="$TOP/ForeverHelper"
[ -f "$SRC/ForeverHelper.toc" ] || { echo "Stažený zip nemá ForeverHelper/ForeverHelper.toc – nic neměním."; exit 1; }

# stará verze do zálohy (jedna poslední), nová na její místo; SavedVariables (nastavení, data) se nemění
mkdir -p "$BACKUP"
if [ -d "$ADDONS/ForeverHelper" ]; then
  rm -rf "$BACKUP/ForeverHelper.predchozi"
  mv "$ADDONS/ForeverHelper" "$BACKUP/ForeverHelper.predchozi"
fi
cp -r "$SRC" "$ADDONS/ForeverHelper"
echo "Hotovo: ForeverHelper $(cat "$TOP/VERSION.txt" 2>/dev/null || echo '?') (předchozí verze: $BACKUP/ForeverHelper.predchozi)"
