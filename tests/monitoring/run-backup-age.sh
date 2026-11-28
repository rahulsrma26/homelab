#!/usr/bin/env bash
# The host scripts written by services/monitoring/utils/install-exporters.sh, with their commands
# stubbed: backup-age-metrics (which snapshots and backups count), the exporter's standby check, ups-metrics.
# Runs in the labber unit-test image (Docker).
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
docker build -q -t labber-unit -f "$repo/tests/labber/Dockerfile.unit" "$repo/tests/labber" >/dev/null
docker run --rm -v "$repo:/repo:ro" labber-unit bats /repo/tests/monitoring/backup-age.bats /repo/tests/monitoring/standby-check.bats /repo/tests/monitoring/ups-metrics.bats
