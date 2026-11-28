#!/bin/sh
# n8n-init: before n8n starts, the report workflow and its credentials from .env, as code: the
# credentials are imported (n8n encrypts them with N8N_ENCRYPTION_KEY), the workflow with its
# placeholders filled, then published (active). Edits to this workflow in the editor are replaced
# on the next start; change workflows/daily-report.json instead. Without a Telegram token: nothing.
set -eu
if [ -z "${TELEGRAM_MANAGER_BOT_TOKEN:-}" ] || [ -z "${TELEGRAM_MANAGER_CHAT_ID:-}" ]; then
    echo "n8n-init: no TELEGRAM_MANAGER_BOT_TOKEN/CHAT_ID: the daily report isn't installed"; exit 0
fi
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
json() { printf '%s' "$1" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>process.stdout.write(JSON.stringify(s)))'; }
cat > "$t/credentials.json" <<JSON
[{"id":"reportTelegram01","name":"Telegram (daily report)","type":"telegramApi",
  "data":{"accessToken":$(json "$TELEGRAM_MANAGER_BOT_TOKEN"),"baseUrl":$(json "${TELEGRAM_API_URL:-https://api.telegram.org}")}},
 {"id":"reportModelKey01","name":"Model key (daily report)","type":"httpHeaderAuth",
  "data":{"name":"Authorization","value":$(json "Bearer ${REPORT_LLM_KEY:-none}")}}]
JSON
# the model's address: empty = none (the plain report); an address nothing answers on fails at once
llm="${REPORT_LLM_URL:-http://127.0.0.1:9}"
sed -e "s|__CHAT_ID__|${TELEGRAM_MANAGER_CHAT_ID}|g" -e "s|__LLM_URL__|${llm%/}|g" \
    -e "s|__LLM_MODEL__|${REPORT_LLM_MODEL:-default}|g" -e "s|__HOUR__|${REPORT_HOUR_UTC:-15}|g" \
    /workflows/daily-report.json > "$t/daily-report.json"
n8n import:credentials --input="$t/credentials.json" >/dev/null
n8n import:workflow --input="$t/daily-report.json" >/dev/null
n8n publish:workflow --id=dailyReport00001 >/dev/null
echo "n8n-init: the daily report installed (active, ${REPORT_HOUR_UTC:-15}:00 UTC)"
