n8n — workflow automation: collects events (alerts, releases), writes digests, wakes the agent.
Docs: https://docs.n8n.io

Services:
  n8n     :5678 (behind the reverse proxy: n8n.home.<domain>)
  report  :8099 inside the stack only: the daily report's facts (below)
  n8n-init  runs before n8n on each start: the daily report's workflow and credentials

Data: N8N_DATA (SQLite: workflows, credentials, execution history), owned by PUID:PGID (1000);
REPORT_DIR (the daily reports).
Put it on a backed-up dataset. N8N_ENCRYPTION_KEY encrypts the stored credentials: keep it in
the password manager too, or a restore can't read them.

First start: open the editor, create the owner account. Execution history is pruned after
N8N_EXECUTIONS_MAX_AGE_HOURS (14 days).

Behind Traefik: a route to <guest>:5678 (websockets pass by default); N8N_HOST is the name
it's reached at. The guest's firewall: 5678 from the reverse proxy only.

Tests: tests/seed creates the owner and a workflow; tests/check finds it again (CI: across an
upgrade); tests/check --live only asks /healthz/readiness.

Daily report (optional; installed when TELEGRAM_MANAGER_BOT_TOKEN and _CHAT_ID are set):
  Every day at REPORT_HOUR_UTC, one message to the quiet Telegram chat, only if there's something
  to say, in a fixed shape: Needs you · Done · FYI.
  - report (container): reads the facts, read-only: Prometheus (alerts over the day, reboots,
    fullest disk, hottest disk, promotions, pending security updates), Loki (hosts logging ≥ 3×
    their usual error-like lines, each with its most frequent one; the top error lines), Forgejo
    (PRs merged and opened). A source that doesn't answer becomes a line, not a failure.
  - the workflow (workflows/daily-report.json): facts → the model rewords them (REPORT_LLM_*,
    OpenAI-compatible) → Telegram → a copy in REPORT_DIR/YYYY-MM-DD.md. The model's text is used
    only if it kept the title and everything under "Needs you"; otherwise, or with no model, the
    plain report goes out.
  - n8n-init installs the workflow and its credentials from .env on every start (n8n encrypts the
    credentials). Edits to this workflow in the editor are replaced then: change the JSON instead.
    Run it by hand: the editor's "Run now", or
      docker compose exec -e N8N_RUNNERS_BROKER_PORT=5690 n8n n8n execute --id dailyReport00001
  - The guest needs to reach: Prometheus and Loki (queries need no token), Forgejo's API, the
    model, api.telegram.org. Past reports: GET http://report:8099/reports (inside the network).
  - PUID/PGID: 1000 (the image's user; n8n doesn't start as another uid).
  Tests: tests/n8n/run-daily-report.sh (the real workflow against a stub of every source, the
  model and Telegram) and tests/n8n/test_report.py.
