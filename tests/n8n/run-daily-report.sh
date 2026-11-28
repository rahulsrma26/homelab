#!/usr/bin/env bash
# The daily report end to end: the template's n8n, n8n-init and report containers with the real
# workflow, against a stub (tests/n8n/stub.py) for Prometheus, Loki, Forgejo, the model and Telegram.
#   - n8n-init installs the workflow active, with its credentials
#   - a run sends one message to the chat: the model's wording when it kept what needs you, the
#     plain report when the model drops it or is down; a quiet day sends nothing
#   - each sent report is kept in REPORT_DIR
# Then the report service's unit tests. Needs Docker.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
python3 -m unittest "$here/test_report.py" 2>&1 | tail -1 | grep -qx OK || { python3 -m unittest -v "$here/test_report.py"; exit 1; }
echo "ok   report.py unit tests"

work=$(mktemp -d); p="n8n-report-test-$$"
cp -r "$repo/services/n8n/." "$work/"
mkdir -p "$work/data" "$work/reports"
py=$(sed -nE 's/^FROM (python:[^ ]+).*/\1/p' "$repo/services/n8n/report/Dockerfile")
cat > "$work/.env" <<EOF
N8N_HOST=localhost
PORT=$((25000 + RANDOM % 5000))
N8N_ENCRYPTION_KEY=$(openssl rand -hex 32)
N8N_DATA=./data
PUID=1000
PGID=1000
N8N_PROTOCOL=http
N8N_SECURE_COOKIE=false
REPORT_PROMETHEUS_URL=http://stub:8000
REPORT_LOKI_URL=http://stub:8000
REPORT_FORGEJO_URL=http://stub:8000
REPORT_FORGEJO_REPOS=o/homelab
TELEGRAM_MANAGER_BOT_TOKEN=123:stub-token
TELEGRAM_MANAGER_CHAT_ID=-100123
TELEGRAM_API_URL=http://stub:8000
REPORT_LLM_URL=http://stub:8000
REPORT_LLM_MODEL=stub
REPORT_LLM_KEY=stub-key
REPORT_DIR=./reports
EOF
cat > "$work/compose.test.yml" <<EOF
services:
  stub:
    image: $py
    command: ["python3", "-u", "/stub.py"]
    volumes: ["$here/stub.py:/stub.py:ro"]
  n8n:
    depends_on: {stub: {condition: service_started}}
EOF
dc() { (cd "$work" && docker compose -p "$p" -f docker-compose.yml -f compose.test.yml "$@"); }
cleanup() { dc down -v >/dev/null 2>&1 || true; docker run --rm -v "$work:/w" "$py" rm -rf /w/data /w/reports >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; dc logs --no-color --tail 20 n8n-init report n8n >&2 || true; exit 1; }

docker run --rm -v "$work:/w" "$py" chown 1000:1000 /w/data /w/reports   # the image's user (node, 1000)
dc up -d --build --wait >/dev/null 2>&1 || fail "the stack didn't come up healthy"
dc logs --no-color n8n-init | grep -q 'the daily report installed (active' || fail "n8n-init didn't install the report"
dc exec -T n8n n8n list:workflow --active=true 2>/dev/null | grep -q '^dailyReport00001|Daily report$' || fail "the workflow isn't active"
echo "ok   n8n-init: the workflow installed and active, its credentials imported"

stub() { dc exec -T report python3 -c "import json,sys,urllib.request as u; d=sys.argv[2].encode() if len(sys.argv)>2 else None; print(u.urlopen(u.Request('http://stub:8000'+sys.argv[1], data=d, headers={'Content-Type':'application/json'}), timeout=10).read().decode())" "$@"; }
run_once() {   # run_once <model> <facts>: one run of the workflow → the messages Telegram got (JSON)
    stub /mode "{\"model\":\"$1\",\"facts\":\"$2\"}" >/dev/null
    # a one-off run next to the running n8n: its own task-broker port (5679 is the server's)
    dc exec -T -e N8N_RUNNERS_BROKER_PORT=5690 n8n n8n execute --id dailyReport00001 >/dev/null 2>&1 || true
    stub /sent
}
check() {   # check <what> <python expression on `sent` (the list of messages)>
    if python3 -c "import json,sys; sent=json.loads(sys.stdin.read()); sys.exit(0 if ($2) else 1)" <<< "$sent"; then
        echo "ok   $1"
    else echo "sent: $sent" >&2; fail "$1"; fi
}

sent=$(run_once good busy)
check "a run sends one message, to the chat, through the bot's token" \
      "len(sent)==1 and sent[0]['chat_id'] in (-100123,'-100123') and '/bot123:stub-token/sendMessage' in sent[0]['path']"
check "… the model's wording, with what needs you (HostDown: stubhost) and what was done" \
      "'(worded by the model)' in sent[0]['text'] and 'HostDown: stubhost' in sent[0]['text'] and '2 releases promoted' in sent[0]['text']"
today=$(date -u +%F)
grep -q 'worded by the model' "$work/reports/$today.md" 2>/dev/null || fail "the sent report wasn't kept in REPORT_DIR"
echo "ok   … and kept as reports/$today.md"

sent=$(run_once drop busy)
check "a model that drops what needs you: the plain report instead" \
      "len(sent)==1 and 'HostDown: stubhost' in sent[0]['text'] and 'All quiet' not in sent[0]['text'] and 'worded' not in sent[0]['text']"
sent=$(run_once down busy)
check "the model down: the plain report" "len(sent)==1 and 'HostDown: stubhost' in sent[0]['text']"
sent=$(run_once good quiet)
check "a quiet day: no message" "sent == []"
