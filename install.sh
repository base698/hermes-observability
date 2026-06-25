#!/usr/bin/env bash
# Install the Hermes observability stack on a Raspberry Pi (or any Linux host):
#   - node_exporter   (host metrics: disk/CPU/mem/net)        -> :9100
#   - prometheus      (scrape + store, 30d retention)          -> :9090
#   - hermes-metrics-exporter (tokens/cost/requests/sessions)  -> :9101
# All three as **system** systemd services (survive reboots). Idempotent &
# re-runnable. Portable: run this on a fresh Pi to get the same stack.
#
# Usage:  sudo bash observability/install.sh [HERMES_USER]
#   HERMES_USER defaults to the owner of ~/.hermes (or 'base698').
set -euo pipefail

NODE_EXPORTER_VERSION="${NODE_EXPORTER_VERSION:-1.8.2}"
PROMETHEUS_VERSION="${PROMETHEUS_VERSION:-2.54.1}"
ALERTMANAGER_VERSION="${ALERTMANAGER_VERSION:-0.27.0}"
DEADMAN_URL="${DEADMAN_URL:-}"   # external heartbeat ping URL (healthchecks.io etc.); optional
HERE="$(cd "$(dirname "$0")" && pwd)"

[ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo bash $0"; exit 1; }

# --- detect arch ---
case "$(uname -m)" in
  aarch64|arm64) ARCH=arm64 ;;
  x86_64|amd64)  ARCH=amd64 ;;
  armv7l)        ARCH=armv7 ;;
  *) echo "Unsupported arch $(uname -m)"; exit 1 ;;
esac

# --- detect hermes user + home ---
HERMES_USER="${1:-}"
if [ -z "$HERMES_USER" ]; then
  if [ -d /home/base698/.hermes ]; then HERMES_USER=base698
  else HERMES_USER="$(ls -ld /home/*/.hermes 2>/dev/null | head -1 | awk '{print $3}')"; fi
fi
[ -n "$HERMES_USER" ] || { echo "Could not detect HERMES_USER; pass it as arg 1"; exit 1; }
HERMES_HOME="$(getent passwd "$HERMES_USER" | cut -d: -f6)/.hermes"
echo "→ arch=$ARCH  hermes_user=$HERMES_USER  hermes_home=$HERMES_HOME"

dl() { # dl <url> <out>
  echo "  downloading $1"
  curl -fSL --retry 3 -o "$2" "$1"
}

# ---------------------------------------------------------------- node_exporter
echo "== node_exporter $NODE_EXPORTER_VERSION =="
id node_exporter &>/dev/null || useradd -r -s /usr/sbin/nologin node_exporter
NE="node_exporter-${NODE_EXPORTER_VERSION}.linux-${ARCH}"
TMP="$(mktemp -d)"
dl "https://github.com/prometheus/node_exporter/releases/download/v${NODE_EXPORTER_VERSION}/${NE}.tar.gz" "$TMP/ne.tgz"
tar -xzf "$TMP/ne.tgz" -C "$TMP"
install -m 0755 "$TMP/$NE/node_exporter" /usr/local/bin/node_exporter

# ------------------------------------------------------------------- prometheus
echo "== prometheus $PROMETHEUS_VERSION =="
id prometheus &>/dev/null || useradd -r -s /usr/sbin/nologin prometheus
PR="prometheus-${PROMETHEUS_VERSION}.linux-${ARCH}"
dl "https://github.com/prometheus/prometheus/releases/download/v${PROMETHEUS_VERSION}/${PR}.tar.gz" "$TMP/pr.tgz"
tar -xzf "$TMP/pr.tgz" -C "$TMP"
install -m 0755 "$TMP/$PR/prometheus" /usr/local/bin/prometheus
install -m 0755 "$TMP/$PR/promtool"   /usr/local/bin/promtool
mkdir -p /etc/prometheus /var/lib/prometheus
cp -r "$TMP/$PR/consoles" "$TMP/$PR/console_libraries" /etc/prometheus/
# Install our scrape config (don't clobber an edited one without a backup).
if [ -f /etc/prometheus/prometheus.yml ]; then cp /etc/prometheus/prometheus.yml "/etc/prometheus/prometheus.yml.bak.$(date +%s)"; fi
cp "$HERE/prometheus.yml" /etc/prometheus/prometheus.yml
cp "$HERE/rules.yml"      /etc/prometheus/rules.yml
chown -R prometheus:prometheus /etc/prometheus /var/lib/prometheus

# ------------------------------------------------------------------ alertmanager
echo "== alertmanager $ALERTMANAGER_VERSION =="
id alertmanager &>/dev/null || useradd -r -s /usr/sbin/nologin alertmanager
AM="alertmanager-${ALERTMANAGER_VERSION}.linux-${ARCH}"
dl "https://github.com/prometheus/alertmanager/releases/download/v${ALERTMANAGER_VERSION}/${AM}.tar.gz" "$TMP/am.tgz"
tar -xzf "$TMP/am.tgz" -C "$TMP"
install -m 0755 "$TMP/$AM/alertmanager" /usr/local/bin/alertmanager
install -m 0755 "$TMP/$AM/amtool"       /usr/local/bin/amtool
mkdir -p /etc/alertmanager /var/lib/alertmanager
# Generate alertmanager.yml from the gateway .env (no secrets in the repo).
TG_TOKEN="$(grep -E '^TELEGRAM_BOT_TOKEN=' "$HERMES_HOME/.env" 2>/dev/null | head -1 | cut -d= -f2-)"
TG_CHAT="$(grep -E '^TELEGRAM_HOME_CHANNEL=' "$HERMES_HOME/.env" 2>/dev/null | head -1 | cut -d= -f2-)"
[ -n "$TG_TOKEN" ] || echo "  WARN: TELEGRAM_BOT_TOKEN not found in $HERMES_HOME/.env — Telegram alerts won't send"
if [ -f /etc/alertmanager/alertmanager.yml ]; then cp /etc/alertmanager/alertmanager.yml "/etc/alertmanager/alertmanager.yml.bak.$(date +%s)"; fi
{
  echo "global:"
  echo "  resolve_timeout: 5m"
  echo "route:"
  echo "  receiver: telegram"
  echo "  group_by: ['alertname']"
  echo "  group_wait: 30s"
  echo "  group_interval: 5m"
  echo "  repeat_interval: 4h"
  echo "  routes:"
  echo "    - matchers: ['alertname = \"Watchdog\"']"
  echo "      receiver: deadman"
  echo "      group_wait: 0s"
  echo "      group_interval: 1m"
  echo "      repeat_interval: 1m"
  echo "receivers:"
  echo "  - name: telegram"
  echo "    telegram_configs:"
  echo "      - bot_token: '${TG_TOKEN}'"
  echo "        chat_id: ${TG_CHAT}"
  echo "        send_resolved: true"
  echo "        parse_mode: HTML"
  echo "  - name: deadman"
  if [ -n "$DEADMAN_URL" ]; then
    echo "    webhook_configs:"
    echo "      - url: '${DEADMAN_URL}'"
    echo "        send_resolved: false"
  fi
} > /etc/alertmanager/alertmanager.yml
chown -R alertmanager:alertmanager /etc/alertmanager /var/lib/alertmanager
/usr/local/bin/amtool check-config /etc/alertmanager/alertmanager.yml || echo "  WARN: alertmanager config check failed"

# ------------------------------------------------------- hermes metrics exporter
echo "== hermes-metrics-exporter =="
mkdir -p /opt/hermes-exporter
install -m 0755 "$HERE/exporter/hermes_metrics_exporter.py" /opt/hermes-exporter/hermes_metrics_exporter.py
# Contained venv (prefer uv per house rule; fall back to python -m venv).
if [ ! -x /opt/hermes-exporter/venv/bin/python ]; then
  if command -v uv &>/dev/null; then
    uv venv /opt/hermes-exporter/venv
    VENV_PY=/opt/hermes-exporter/venv/bin/python
    uv pip install --python "$VENV_PY" prometheus_client
  else
    python3 -m venv /opt/hermes-exporter/venv
    /opt/hermes-exporter/venv/bin/pip install -q --upgrade pip prometheus_client
  fi
else
  /opt/hermes-exporter/venv/bin/pip install -q prometheus_client || true
fi
chown -R "$HERMES_USER":"$HERMES_USER" /opt/hermes-exporter

# -------------------------------------------------------------- systemd units
echo "== systemd units =="
cp "$HERE/systemd/node_exporter.service" /etc/systemd/system/node_exporter.service
cp "$HERE/systemd/prometheus.service"    /etc/systemd/system/prometheus.service
cp "$HERE/systemd/alertmanager.service"  /etc/systemd/system/alertmanager.service
sed -e "s|@HERMES_USER@|$HERMES_USER|g" -e "s|@HERMES_HOME@|$HERMES_HOME|g" \
  "$HERE/systemd/hermes-metrics-exporter.service" > /etc/systemd/system/hermes-metrics-exporter.service

systemctl daemon-reload
systemctl enable --now node_exporter.service
systemctl enable --now alertmanager.service
systemctl enable --now hermes-metrics-exporter.service
# (re)start prometheus last so re-runs pick up rules + alerting + new scrape jobs
systemctl enable prometheus.service
systemctl restart prometheus.service

rm -rf "$TMP"
echo
echo "✓ done. Services:"
for s in node_exporter prometheus alertmanager hermes-metrics-exporter; do
  printf "  %-26s %s\n" "$s" "$(systemctl is-active $s 2>/dev/null)"
done
echo "  node_exporter  → http://localhost:9100/metrics"
echo "  hermes metrics → http://localhost:9101/metrics"
echo "  prometheus UI  → http://localhost:9090   (targets: /targets)"
