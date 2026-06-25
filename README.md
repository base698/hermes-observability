# Hermes Observability

Lightweight, **self-hosted observability for an AI agent (or any app) running on a Raspberry Pi** — tokens, cost, request/error rates, latency, and disk, plus alerting to Telegram and an **off-box deadman heartbeat** so you still get paged if the whole Pi dies.

Built for the [Hermes](https://westcot.io/projects/hermes-observability/) agent, but it's just Prometheus + a small exporter + a static dashboard — point it at your own SQLite metrics DB and it works for anything.

![Dashboard](docs/dashboard.png)

The standalone dashboard (no Grafana) — house-styled, queries Prometheus directly, and prioritizes **cost → errors → latency**, with a per-session panel to catch runaway loops.

---

## What you get

Three **system** systemd services (survive reboots), installed by one idempotent script — re-run it on any Pi to reproduce the stack:

| Service | Port | What |
|---|---|---|
| `node_exporter` | 9100 | host metrics — **disk space**, CPU, memory, network |
| `hermes-metrics-exporter` | 9101 | agent metrics from a SQLite `state.db` (below) + an API health probe |
| `prometheus` | 9090 | scrapes both every 30s, stores 30d; UI at `/`, scrape health at `/targets` |

Plus **Alertmanager → Telegram** and an off-box **deadman heartbeat** that runs on a separate always-on box (e.g. a NAS).

## Quick start

```bash
git clone https://github.com/base698/hermes-observability.git
cd hermes-observability
sudo bash install.sh            # auto-detects arch (arm64/amd64) + the run user
# or: sudo bash install.sh <run_user>
```

Idempotent. Pins `node_exporter` + `prometheus` versions (override with `NODE_EXPORTER_VERSION` / `PROMETHEUS_VERSION`). The exporter runs in its own contained venv at `/opt/hermes-exporter/venv` (uv if present, else `python -m venv`).

## Configuration

The exporter is configured entirely by environment variables — **no code changes to adapt it to your app:**

| Var | Default | Purpose |
|---|---|---|
| `HERMES_STATE_DB` | `~/.hermes/state.db` | SQLite DB to read (opened **read-only**) |
| `HERMES_API_HEALTH` | `http://127.0.0.1:8642/health` | health endpoint to probe for `up` + latency |
| `EXPORTER_PORT` | `9101` | port the exporter serves `/metrics` on |

### The `state.db` schema it expects

The exporter only **reads** a `sessions` table; no writes, no app changes. Each row is one agent turn/session with (at minimum) these columns:

```
input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
reasoning_tokens, estimated_cost_usd, actual_cost_usd,
model, billing_provider, source,
api_call_count, tool_call_count, message_count, end_reason
```

To use this with **your own** app, either write that table, or adjust the SQL in
`exporter/hermes_metrics_exporter.py` to match your schema. Everything downstream
(Prometheus, alerts, dashboard) is generic.

## Metrics (`:9101/metrics`)

- `hermes_input_tokens_total` / `output` / `cache_read` / `cache_write` / `reasoning_tokens_total` — labels `{source, model, provider}`
- `hermes_estimated_cost_usd_total`, `hermes_actual_cost_usd_total` — `{model, provider}`
- `hermes_api_calls_total{source,model,provider}`, `hermes_tool_calls_total`
- `hermes_sessions_total{source,model,end_reason}`, `hermes_messages_total`, `hermes_sessions_active`
- `hermes_session_duration_seconds` — histogram (latency proxy)
- `hermes_api_up`, `hermes_api_health_latency_seconds` — health probe

## Alerting (Alertmanager → Telegram)

`install.sh` installs Alertmanager (`:9093`) and generates its config from a `.env`
(reuses a `TELEGRAM_BOT_TOKEN` + channel — no new bot needed). Rules in `rules.yml`:
**LowDisk / DiskAlmostFull**, **ElevatedApiErrorRate**, **ApiServerDown**,
**RunawayCostRate**, and an always-firing **Watchdog** (deadman). See
`alertmanager.yml.example`.

## Off-box deadman heartbeat

If the whole Pi dies, Prometheus + Alertmanager die with it — so the deadman runs
**on a separate always-on box** (a NAS works great): `heartbeat/pi-heartbeat.sh`
probes the Pi's Prometheus every ~5 min and Telegrams you if it's unreachable for N
checks (and on recovery). POSIX sh, no dependencies — schedule it via cron or your
NAS task scheduler.

## Standalone dashboard (no Grafana)

`dashboard/index.html` is a self-contained page that queries Prometheus directly
(Chart.js via CDN), 20s auto-refresh, cost → errors → latency. Open it in any browser
on your network; the Prometheus URL is editable in the top-right (persisted to
localStorage). Requires Prometheus CORS (already set in `systemd/prometheus.service`:
`--web.cors.origin=.*`). Grafana still works too — point it at `:9090`.

## License

MIT © 2026 Justin Thomas
