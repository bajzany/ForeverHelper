#!/bin/bash
# Aktualizace addonu ForeverHelper ze soukromého GitHub repozitáře – funguje z jakékoli sítě (5.12.2026).
# Steam Deck (Desktop mode / Konsole):  bash ~/aktualizuj_foreverhelper.sh
# Bez tokenu: funguje, když je repozitář zrovna přepnutý na veřejný (Settings > Change visibility).
# S tokenem i u soukromého: GitHub > Settings > Developer settings > Fine-grained token, jen tento repozitář,
# Contents: Read-only -> ulož do ~/.config/foreverhelper/token (chmod 600). Hra musí být vypnutá.
set -euo pipefail

REPO="${FH_REPO:-bajzany/ForeverHelper}"
TOKEN_FILE="$HOME/.config/foreverhelper/token"
ADDONS="${FH_ADDONS:-$HOME/Downloads/World of Warcraft/_forever_/Interface/AddOns}"
BACKUP="$(dirname "$ADDONS")/AddOns_zaloha"
TMP=""
# spuštěno z ikony (FH_PAUSE=1): okno se nezavře, dokud si výsledek nepřečteš
cleanup() {
  [ -n "$TMP" ] && rm -rf "$TMP"
  if [ -n "${FH_PAUSE:-}" ]; then echo; read -rp "Enter = zavřít okno " _ || true; fi
}
trap cleanup EXIT

# hra = proces, jehož PROGRAM je Wow.exe / WowClassic.exe (jméno procesu nebo 1. položka příkazu);
# ne „text Wow.exe kdekoli v příkazu“ – to chytalo i terminál/skript, který to slovo jen obsahoval
game_running() {
  local p a c
  for p in /proc/[0-9]*; do
    c="$(cat "$p/comm" 2>/dev/null)" || continue
    a="$(tr '\0' '\n' < "$p/cmdline" 2>/dev/null | head -n1)" || continue
    case "${c,,}|${a,,}" in wow.exe\|*|wowclassic.exe\|*|*wow.exe|*wowclassic.exe) return 0 ;; esac
  done
  return 1
}
if game_running; then
  echo "Hra běží – nejdřív ji vypni (addon se za běhu hry nemění)."
  exit 1
fi
[ -d "$ADDONS" ] || { echo "Složka addonů neexistuje: $ADDONS"; exit 1; }
TMP="$(mktemp -d)"
echo "Stahuji ForeverHelper z GitHubu…"
if [ -s "$TOKEN_FILE" ]; then
  curl -fL --progress-bar -H "Authorization: Bearer $(tr -d '[:space:]' < "$TOKEN_FILE")" \
       -H "Accept: application/vnd.github+json" \
       -o "$TMP/fh.zip" "https://api.github.com/repos/$REPO/zipball/main" \
    || { echo "Stažení selhalo (internet? platný token?)."; exit 1; }
else
  curl -fL --progress-bar -o "$TMP/fh.zip" "https://github.com/$REPO/archive/refs/heads/main.zip" \
    || { echo "Stažení selhalo – je repozitář přepnutý na veřejný? (nebo nastav token, viz začátek skriptu)"; exit 1; }
fi
echo "Rozbaluji a instaluji…"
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
