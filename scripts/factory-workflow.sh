#!/usr/bin/env bash
# Entwicklungs-Workflow der Factory anzeigen oder umschalten (gilt für alle angebundenen Repos).
#
#   factory-workflow                  zeigt den aktiven Workflow und die verfügbaren
#   factory-workflow pocock           schaltet auf Matt Pococks Workflow um
#   factory-workflow starter-kit      schaltet zurück auf den bisherigen Workflow
#
# Optionen:
#   --timeout <minuten>   Zeitlimit pro Lauf mitsetzen (pocock setzt sonst mindestens 120)
#   --force               auch umschalten, während Agent-Läufe arbeiten
set -euo pipefail

FACTORY_DIR="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CONFIG="${FACTORY_CONFIG:-/etc/software-factory/config.json}"
SERVICE=software-factory
POCOCK_MIN_TIMEOUT=120
GH_MIN=2.94.0

die() { echo "✗ $*" >&2; exit 1; }
usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

available() {
  local d
  for d in "$FACTORY_DIR"/workflows/*/; do
    [ -f "$d/workflow.md" ] && basename "$d"
  done
}

show() {
  local wf timeout
  wf=$(jq -r '.workflow // "starter-kit"' "$CONFIG")
  timeout=$(jq -r '.jobTimeoutMinutes // 90' "$CONFIG")
  echo "Aktiver Workflow: $wf (Zeitlimit pro Lauf: $timeout Minuten)"
  echo "Verfügbar:"
  available | while read -r w; do
    if [ "$w" = "$wf" ]; then echo "  * $w"; else echo "    $w"; fi
  done
  echo "Umschalten: factory-workflow <name>"
}

TARGET="" TIMEOUT="" FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage ;;
    --force) FORCE=1 ;;
    --timeout) shift; TIMEOUT="${1:-}"; [[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "--timeout braucht eine Zahl in Minuten" ;;
    -*) echo "Unbekannte Option: $1" >&2; usage 1 ;;
    *) [ -z "$TARGET" ] || die "Nur einen Workflow angeben"; TARGET="$1" ;;
  esac
  shift
done

command -v jq >/dev/null || die "jq fehlt (apt-get install jq)"
[ -f "$CONFIG" ] || die "Konfiguration nicht gefunden: $CONFIG"

if [ -z "$TARGET" ]; then show; exit 0; fi

[ "$(id -u)" -eq 0 ] || die "Bitte als root ausführen"
available | grep -x -- "$TARGET" >/dev/null || die "Unbekannter Workflow '$TARGET'. Verfügbar: $(available | tr '\n' ' ')"

CURRENT=$(jq -r '.workflow // "starter-kit"' "$CONFIG")
CUR_TIMEOUT=$(jq -r '.jobTimeoutMinutes // 90' "$CONFIG")
NEW_TIMEOUT="${TIMEOUT:-$CUR_TIMEOUT}"
if [ "$TARGET" = "pocock" ] && [ -z "$TIMEOUT" ] && [ "$CUR_TIMEOUT" -lt "$POCOCK_MIN_TIMEOUT" ]; then
  NEW_TIMEOUT=$POCOCK_MIN_TIMEOUT
fi

if [ "$TARGET" = "$CURRENT" ] && [ "$NEW_TIMEOUT" = "$CUR_TIMEOUT" ]; then
  echo "Workflow ist schon $TARGET (Zeitlimit $CUR_TIMEOUT Minuten). Nichts geändert."
  exit 0
fi

# Voraussetzungen für Matt Pococks Workflow
if [ "$TARGET" = "pocock" ]; then
  GH_VERSION=$(gh --version 2>/dev/null | head -n 1 | awk '{print $3}')
  [ -n "$GH_VERSION" ] || die "GitHub CLI (gh) nicht gefunden"
  printf '%s\n%s\n' "$GH_MIN" "$GH_VERSION" | sort -V -C \
    || die "gh $GH_VERSION ist zu alt, pocock braucht ab $GH_MIN (Sub-Issues). Update: sudo apt update && sudo apt install gh"
  IMAGE=$(jq -r '.image // "software-factory-job:latest"' "$CONFIG")
  docker run --rm --entrypoint sh "$IMAGE" -c \
    'test -f /factory/workflows/pocock/steps/finish.md && test -d /home/pwuser/.claude/skills/to-tickets && test -d /home/pwuser/.claude/skills/implement-spec' \
    >/dev/null 2>&1 \
    || die "Das Job-Image $IMAGE enthält Matt Pococks Skills noch nicht. Erst factory-rollout ausführen."
fi

# Laufende Agent-Läufe arbeiten mit dem alten Workflow weiter, ihre nächste Phase liefe schon mit dem neuen
RUNNING=$(docker ps --filter label=software-factory=1 --format '{{.Label "sf.repo"}}#{{.Label "sf.issue"}} ({{.Label "sf.phase"}})' 2>/dev/null || true)
if [ -n "$RUNNING" ] && [ "$FORCE" -eq 0 ]; then
  echo "Gerade arbeiten Agent-Läufe:" >&2
  echo "$RUNNING" | sed 's/^/  /' >&2
  die "Warte, bis sie fertig sind, oder schalte mit --force trotzdem um (die nächste Phase dieser Issues läuft dann schon mit $TARGET)."
fi

cp -p "$CONFIG" "$CONFIG.vorher"
TMP=$(mktemp "$CONFIG.XXXXXX")
trap 'rm -f "$TMP"' EXIT
jq --arg wf "$TARGET" --argjson t "$NEW_TIMEOUT" '.workflow = $wf | .jobTimeoutMinutes = $t' "$CONFIG" > "$TMP"
chmod 600 "$TMP"
mv "$TMP" "$CONFIG"
trap - EXIT

systemctl restart "$SERVICE"
echo "✓ Workflow: $CURRENT → $TARGET (Zeitlimit pro Lauf: $NEW_TIMEOUT Minuten)"
echo "  Vorheriger Stand: $CONFIG.vorher"
echo "  Logs: journalctl -u $SERVICE -f"
