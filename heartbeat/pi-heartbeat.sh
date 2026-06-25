#!/bin/sh
# Pi deadman heartbeat — runs ON the Synology NAS (always-on, off the Pi) from a
# scheduled task every ~5 min. Probes the Pi's Prometheus; if it's unreachable
# for >= FAILS consecutive checks, sends ONE Telegram alert (and one on recovery).
# Independent of the Pi, so it survives the whole box / network going down — the
# alert the in-Pi Alertmanager can't send when the Pi is dead.
#
# Config: edit pi-heartbeat.env next to this script (TG_TOKEN, TG_CHAT). POSIX sh
# (Synology busybox ash compatible).
set -u
DIR="$(dirname "$0")"
[ -f "$DIR/pi-heartbeat.env" ] && . "$DIR/pi-heartbeat.env"

PI_HEALTH_URL="${PI_HEALTH_URL:-http://netexplore:9090/-/healthy}"
FAILS="${FAILS:-2}"
STATE="${STATE:-$DIR/.pi-heartbeat.state}"
: "${TG_TOKEN:?set TG_TOKEN in pi-heartbeat.env}"
: "${TG_CHAT:?set TG_CHAT in pi-heartbeat.env}"

tg() {
  curl -s -m 15 "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TG_CHAT}" --data-urlencode "text=$1" >/dev/null 2>&1
}

count="$(cat "$STATE" 2>/dev/null || echo 0)"
case "$count" in ''|*[!0-9]*) count=0 ;; esac

if curl -fsS -m 10 -o /dev/null "$PI_HEALTH_URL" 2>/dev/null; then
  # Pi is up. If we'd previously alerted, send a recovery note.
  if [ "$count" -ge "$FAILS" ]; then
    tg "✅ Pi (netexplore) is back UP — Prometheus reachable again."
  fi
  echo 0 > "$STATE"
else
  count=$((count + 1))
  echo "$count" > "$STATE"
  # Alert exactly once, when we cross the threshold (no spam).
  if [ "$count" -eq "$FAILS" ]; then
    tg "🚨 Pi (netexplore) DOWN — Prometheus unreachable for ${FAILS} checks. The whole box or network may be down (in-Pi alerts can't reach you)."
  fi
fi
