#!/usr/bin/env bash
# Telegram messages from the real Alertmanager: an alert whose labels and summary hold Markdown's
# special characters (a disk model INTEL_SSDSC2KB019T8, smartctl_exporter, a * and a `) must reach
# the chat; a stub of Telegram's API (telegram_stub.py) refuses unbalanced Markdown as Telegram does.
# Needs Docker.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cfg="$here/../../services/monitoring/config/alertmanager/alertmanager.yml"
am=$(sed -nE 's/^ *image: *(prom\/alertmanager):(\$\{[A-Z_]+:-([^}]+)\}|([^ ]+)).*/\1:\3\4/p' "$here/../../services/monitoring/docker-compose.yml")
py=python:3.13-alpine
t=$(mktemp -d); chmod 755 "$t"; net="tg-test-$$"
cleanup() { docker rm -f "tg-stub-$$" "tg-am-$$" >/dev/null 2>&1 || true; docker network rm "$net" >/dev/null 2>&1 || true; rm -rf "$t"; }
trap cleanup EXIT
sed "s|\${TELEGRAM_BOT_TOKEN}|123:loud|g; s|\${TELEGRAM_CHAT_ID}|-1001|g; s|\${TELEGRAM_MANAGER_BOT_TOKEN}|456:quiet|g; s|\${TELEGRAM_MANAGER_CHAT_ID}|-1002|g" "$cfg" \
    | sed "s|^\(\s*\)- bot_token:|\1- api_url: 'http://stub:8000'\n\1  bot_token:|" > "$t/alertmanager.yml"
echo "  - name: 'watchdog'" >> "$t/alertmanager.yml"
sed -i 's/group_wait: 1m/group_wait: 1s/; s/group_wait: 30s/group_wait: 1s/' "$t/alertmanager.yml"
chmod 644 "$t/alertmanager.yml"
docker network create "$net" >/dev/null
docker run -d --name "tg-stub-$$" --network "$net" --network-alias stub -v "$here/telegram_stub.py:/s.py:ro" "$py" python3 -u /s.py >/dev/null
docker run -d --name "tg-am-$$" --network "$net" -v "$t:/a:ro" "$am" --config.file=/a/alertmanager.yml >/dev/null
sleep 3
# shellcheck disable=SC2016  # the backticks are the test data
alert='[{"labels":{"alertname":"DiskWritesSurge","instance":"ms01","model":"INTEL_SSDSC2KB019T8","severity":"warning"},
  "annotations":{"summary":"ms01 INTEL_SSDSC2KB019T8 (PHYF_1) wrote 1.2TB in 24 h; smartctl_exporter: *ok* and `x` [y"}}]'
docker exec "tg-am-$$" wget -qO- --header 'Content-Type: application/json' --post-data "$alert" http://127.0.0.1:9093/api/v2/alerts >/dev/null
for _ in $(seq 30); do
    sent=$(docker exec "tg-stub-$$" wget -qO- http://127.0.0.1:8000/sent)
    [[ "$sent" != "[]" ]] && break; sleep 1
done
if ! grep -q 'DiskWritesSurge' <<<"$sent"; then
    echo "FAIL: the alert never reached the chat (Telegram refused it?):"; docker logs "tg-am-$$" 2>&1 | grep -i 'notify' | tail -3; exit 1
fi
grep -q 'INTEL\\\\_SSDSC2KB019T8' <<<"$sent" || { echo "FAIL: the model's _ isn't escaped: $sent"; exit 1; }
echo "ok   a Telegram alert with _ * \` [ in its labels and summary is sent (Markdown escaped)"
