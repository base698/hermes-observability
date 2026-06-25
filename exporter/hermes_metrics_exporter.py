#!/usr/bin/env python3
"""
Hermes metrics exporter — Prometheus exposition for the Hermes agent.

Reads the gateway's SQLite state DB (read-only) on each scrape and exposes
cumulative token usage, cost (estimated + actual), per-model / per-provider
request counts, session/tool-call counts, and a session-duration histogram.
Also probes the api_server `/health` for up/down + latency.

No Hermes core changes required — it only READS `state.db`. Per-HTTP-endpoint
request/error/latency is NOT in state.db; that needs an api_server middleware
(see observability/README.md "v2"). What we expose here:

  hermes_input_tokens_total{source,model,provider}
  hermes_output_tokens_total{...}        cache_read / cache_write / reasoning too
  hermes_estimated_cost_usd_total{model,provider}
  hermes_actual_cost_usd_total{model,provider}
  hermes_sessions_total{source,model,end_reason}
  hermes_api_calls_total{source,model,provider}     (provider/model requests)
  hermes_tool_calls_total{source,model}
  hermes_messages_total
  hermes_session_duration_seconds   (histogram, completed sessions)
  hermes_api_up                     (1/0 from api_server /health)
  hermes_api_health_latency_seconds
  hermes_exporter_scrape_errors_total

Config via env:
  HERMES_STATE_DB   default ~/.hermes/state.db
  HERMES_API_HEALTH default http://127.0.0.1:8642/health
  EXPORTER_PORT     default 9101
"""

import os
import sqlite3
import time
import urllib.request

from prometheus_client import start_http_server
from prometheus_client.core import (
    GaugeMetricFamily,
    CounterMetricFamily,
    HistogramMetricFamily,
    REGISTRY,
)

STATE_DB = os.path.expanduser(os.getenv("HERMES_STATE_DB", "~/.hermes/state.db"))
API_HEALTH = os.getenv("HERMES_API_HEALTH", "http://127.0.0.1:8642/health")
PORT = int(os.getenv("EXPORTER_PORT", "9101"))

# Session-duration histogram buckets (seconds).
_DURATION_BUCKETS = [1, 2, 5, 10, 20, 30, 60, 120, 300, 600, float("inf")]


def _connect():
    # Read-only URI so the exporter never locks the gateway's DB.
    uri = f"file:{STATE_DB}?mode=ro"
    conn = sqlite3.connect(uri, uri=True, timeout=2.0)
    conn.execute("PRAGMA query_only = ON")
    return conn


def _lbl(v):
    return (v if v is not None else "unknown") or "unknown"


class HermesCollector:
    def collect(self):
        scrape_errors = 0

        # ---- api_server health probe (cached lightly by scrape cadence) ----
        api_up, api_latency = 0, 0.0
        try:
            t0 = time.monotonic()
            with urllib.request.urlopen(API_HEALTH, timeout=3) as r:
                api_up = 1 if r.status == 200 else 0
            api_latency = time.monotonic() - t0
        except Exception:
            api_up = 0

        g_up = GaugeMetricFamily("hermes_api_up", "api_server /health reachable (1/0)")
        g_up.add_metric([], api_up)
        yield g_up
        g_lat = GaugeMetricFamily(
            "hermes_api_health_latency_seconds", "api_server /health round-trip seconds")
        g_lat.add_metric([], api_latency)
        yield g_lat

        # ---- token / cost / request metrics from state.db sessions ----
        tok = {
            "input": CounterMetricFamily("hermes_input_tokens", "Input tokens", labels=["source", "model", "provider"]),
            "output": CounterMetricFamily("hermes_output_tokens", "Output tokens", labels=["source", "model", "provider"]),
            "cache_read": CounterMetricFamily("hermes_cache_read_tokens", "Cache-read tokens", labels=["source", "model", "provider"]),
            "cache_write": CounterMetricFamily("hermes_cache_write_tokens", "Cache-write tokens", labels=["source", "model", "provider"]),
            "reasoning": CounterMetricFamily("hermes_reasoning_tokens", "Reasoning tokens", labels=["source", "model", "provider"]),
        }
        est_cost = CounterMetricFamily("hermes_estimated_cost_usd", "Estimated cost USD", labels=["model", "provider"])
        act_cost = CounterMetricFamily("hermes_actual_cost_usd", "Actual cost USD", labels=["model", "provider"])
        api_calls = CounterMetricFamily("hermes_api_calls", "Provider/model API call count", labels=["source", "model", "provider"])
        tool_calls = CounterMetricFamily("hermes_tool_calls", "Tool calls", labels=["source", "model"])
        sessions_total = CounterMetricFamily("hermes_sessions", "Sessions", labels=["source", "model", "end_reason"])
        messages_total = CounterMetricFamily("hermes_messages", "Total messages", labels=[])
        active_g = GaugeMetricFamily("hermes_sessions_active", "Sessions with no ended_at", labels=[])
        dur_hist = HistogramMetricFamily("hermes_session_duration_seconds", "Completed session wall-clock seconds", labels=[])
        sess_cost = GaugeMetricFamily("hermes_session_cost_usd", "Estimated cost per session (sessions started in the last 24h, top 50)", labels=["session_id", "model", "source"])

        try:
            conn = _connect()
            # token/cost/api/tool aggregates grouped by source/model/provider
            rows = conn.execute(
                """
                SELECT COALESCE(source,'unknown'), COALESCE(model,'unknown'),
                       COALESCE(billing_provider,'unknown'),
                       SUM(COALESCE(input_tokens,0)), SUM(COALESCE(output_tokens,0)),
                       SUM(COALESCE(cache_read_tokens,0)), SUM(COALESCE(cache_write_tokens,0)),
                       SUM(COALESCE(reasoning_tokens,0)),
                       SUM(COALESCE(estimated_cost_usd,0)), SUM(COALESCE(actual_cost_usd,0)),
                       SUM(COALESCE(api_call_count,0)), SUM(COALESCE(tool_call_count,0))
                FROM sessions GROUP BY source, model, billing_provider
                """
            ).fetchall()
            for (src, model, prov, it, ot, cr, cw, rt, ec, ac, apc, tc) in rows:
                tok["input"].add_metric([src, model, prov], it)
                tok["output"].add_metric([src, model, prov], ot)
                tok["cache_read"].add_metric([src, model, prov], cr)
                tok["cache_write"].add_metric([src, model, prov], cw)
                tok["reasoning"].add_metric([src, model, prov], rt)
                est_cost.add_metric([model, prov], float(ec))
                act_cost.add_metric([model, prov], float(ac))
                api_calls.add_metric([src, model, prov], apc)
                tool_calls.add_metric([src, model], tc)

            for (src, model, er, n) in conn.execute(
                "SELECT COALESCE(source,'unknown'), COALESCE(model,'unknown'), "
                "COALESCE(end_reason,'open'), COUNT(*) FROM sessions "
                "GROUP BY source, model, end_reason"
            ).fetchall():
                sessions_total.add_metric([src, model, er], n)

            messages_total.add_metric([], conn.execute("SELECT COUNT(*) FROM messages").fetchone()[0])
            active_g.add_metric([], conn.execute("SELECT COUNT(*) FROM sessions WHERE ended_at IS NULL").fetchone()[0])

            # Per-session cost for recent sessions only (bounded cardinality) — feeds
            # the dashboard "top sessions by cost" panel.
            for (sid, smodel, ssrc, scost) in conn.execute(
                "SELECT id, COALESCE(model,'unknown'), COALESCE(source,'unknown'), "
                "COALESCE(estimated_cost_usd,0) FROM sessions "
                "WHERE started_at > (strftime('%s','now') - 86400) AND estimated_cost_usd > 0 "
                "ORDER BY estimated_cost_usd DESC LIMIT 50"
            ).fetchall():
                sess_cost.add_metric([str(sid), smodel, ssrc], float(scost))

            # duration histogram from completed sessions
            durs = [
                d for (d,) in conn.execute(
                    "SELECT (ended_at - started_at) FROM sessions "
                    "WHERE ended_at IS NOT NULL AND started_at IS NOT NULL AND ended_at >= started_at"
                ).fetchall()
            ]
            counts, total = [], 0.0
            for b in _DURATION_BUCKETS:
                # prometheus_client needs the bucket bound as a STRING ("+Inf" for inf).
                le = "+Inf" if b == float("inf") else str(b)
                counts.append((le, float(sum(1 for d in durs if d <= b))))
            total = float(sum(durs))
            dur_hist.add_metric([], counts, sum_value=total)
            conn.close()
        except Exception:
            scrape_errors += 1

        for m in (*tok.values(), est_cost, act_cost, api_calls, tool_calls,
                  sessions_total, messages_total, active_g, dur_hist, sess_cost):
            yield m

        errc = CounterMetricFamily("hermes_exporter_scrape_errors", "Exporter scrape errors")
        errc.add_metric([], scrape_errors)
        yield errc


def main():
    REGISTRY.register(HermesCollector())
    start_http_server(PORT)
    print(f"hermes_metrics_exporter on :{PORT} (db={STATE_DB}, api={API_HEALTH})", flush=True)
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    main()
