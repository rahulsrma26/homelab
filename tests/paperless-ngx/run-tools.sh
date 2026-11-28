#!/usr/bin/env bash
# paperless-ngx's ./tools without a Paperless: the commands that don't need one (cron), with
# crontab, systemctl, journalctl and docker stubbed. Runs in the labber unit-test image (Docker).
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
docker build -q -t labber-unit -f "$repo/tests/labber/Dockerfile.unit" "$repo/tests/labber" >/dev/null
docker run --rm -v "$repo:/repo:ro" labber-unit bats /repo/tests/paperless-ngx/tools.bats
