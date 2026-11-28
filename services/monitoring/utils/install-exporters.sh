#!/bin/bash
# Installs Grafana Alloy and smartctl_exporter as systemd services.
# Alloy replaces node_exporter + promtail: it pushes metrics to Prometheus
# via remote_write and ships journal logs to Loki.
# --igpu also installs Intel iGPU metrics (intel_gpu_top every 15 s, through Alloy).
# smartctl_exporter doesn't check for sleeping disks on a host with a USB disk and no SATA/SAS hard disk.
# --push-token-file PATH: the token of the hosts' group for monitoring's push-gate (kept in
# /etc/alloy/push-token, root and Alloy only; a re-run without it keeps the one there).
#
# Usage:
#   ./install-exporters.sh <prometheus-url> <loki-url> [--igpu] [--push-token-file PATH]
#
# Example:
#   ./install-exporters.sh http://192.168.management.monitoring:9090 http://192.168.management.monitoring:3100 --igpu

set -e

SMARTCTL_EXPORTER_VERSION="0.15.0"
# the release's sha256sums.txt entry for linux-amd64
SMARTCTL_EXPORTER_SHA256="32ff269f2ca5708e2aa8209c715192efcc32f87bd575cae50a76d391a484976e"
ARCH="amd64"

PROMETHEUS_URL="${1}"
LOKI_URL="${2}"
IGPU=0
PUSH_TOKEN=""
PUSH_TOKEN_FILE=/etc/alloy/push-token
shift 2 2>/dev/null || true
while [ $# -gt 0 ]; do
  case "$1" in
    --igpu) IGPU=1; shift ;;
    --push-token-file)
      [ -r "${2:-}" ] || { echo "--push-token-file: can't read '${2:-}'"; exit 1; }
      PUSH_TOKEN=$(tr -d '[:space:]' < "$2")
      [[ "$PUSH_TOKEN" =~ ^[A-Za-z0-9._~+/=-]{32,}$ ]] || { echo "--push-token-file: $2 doesn't hold a token (32+ characters)"; exit 1; }
      shift 2 ;;
    *) echo "Unknown option: $1 (--igpu, --push-token-file PATH)"; exit 1 ;;
  esac
done
# metrics written by local scripts (iGPU), read by Alloy's textfile collector
TEXTFILE_DIR=/var/lib/node-textfile

if [ -z "${PROMETHEUS_URL}" ] || [ -z "${LOKI_URL}" ]; then
  echo "Usage: $0 <prometheus-url> <loki-url> [--igpu] [--push-token-file PATH]"
  exit 1
fi

# catch typos like "http:///host" or a missing scheme before they end up in the config
for url in "${PROMETHEUS_URL}" "${LOKI_URL}"; do
  if [[ ! "${url}" =~ ^https?://[^/]+ ]]; then
    echo "Not a valid URL: ${url} (expected e.g. http://192.168.management.monitoring:9090)"
    exit 1
  fi
done
PROMETHEUS_URL="${PROMETHEUS_URL%/}"
LOKI_URL="${LOKI_URL%/}"

echo "=== Installing smartctl_exporter v${SMARTCTL_EXPORTER_VERSION} ==="

tgz=/tmp/smartctl_exporter-${SMARTCTL_EXPORTER_VERSION}.tar.gz
curl -fsSL -o "$tgz" "https://github.com/prometheus-community/smartctl_exporter/releases/download/v${SMARTCTL_EXPORTER_VERSION}/smartctl_exporter-${SMARTCTL_EXPORTER_VERSION}.linux-${ARCH}.tar.gz"
echo "${SMARTCTL_EXPORTER_SHA256}  $tgz" | sha256sum -c --quiet - || { echo "smartctl_exporter download: checksum mismatch"; rm -f "$tgz"; exit 1; }
tar -xzf "$tgz" -C /tmp/ && rm -f "$tgz"

install -m 755 /tmp/smartctl_exporter-${SMARTCTL_EXPORTER_VERSION}.linux-${ARCH}/smartctl_exporter /usr/local/bin/smartctl_exporter
rm -rf /tmp/smartctl_exporter-*

# --- standby check
# Some USB-SATA bridges answer the power-mode question wrongly now and then (the read fails), so
# with a USB disk and no SATA/SAS hard disk to keep asleep, the exporter doesn't ask it.
POWERMODE_CHECK=standby
if lsblk -dno TRAN | grep -qx usb && ! lsblk -dno ROTA,TRAN | grep -qE '^ *1 +(s?ata|sas)$'; then
  POWERMODE_CHECK=never
fi
# --- end standby check
echo "smartctl_exporter power-mode check: ${POWERMODE_CHECK}"

cat > /etc/systemd/system/smartctl_exporter.service << EOF
[Unit]
Description=Prometheus smartctl Exporter
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/smartctl_exporter \\
  --smartctl.interval=300s \\
  --smartctl.powermode-check=${POWERMODE_CHECK}
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable smartctl_exporter
systemctl restart smartctl_exporter      # a re-run replaces the binary: start the new one
echo "smartctl_exporter running on :9633"

echo ""
echo "=== Installing Grafana Alloy ==="

apt install -y gpg

mkdir -p /etc/apt/keyrings
wget -q -O /etc/apt/keyrings/grafana.asc https://apt.grafana.com/gpg-full.key
chmod 644 /etc/apt/keyrings/grafana.asc
echo "deb [signed-by=/etc/apt/keyrings/grafana.asc] https://apt.grafana.com stable main" \
  > /etc/apt/sources.list.d/grafana.list

apt update
apt install -y alloy

# journal log access requires these groups
usermod -aG adm alloy
usermod -aG systemd-journal alloy

echo ""
echo "=== Intel iGPU metrics ==="

mkdir -p "${TEXTFILE_DIR}"
chmod 755 "${TEXTFILE_DIR}"
if [ "${IGPU}" = 1 ]; then
  if ! grep -qs 0x8086 /sys/class/drm/card*/device/vendor; then
    echo "No Intel GPU found (/sys/class/drm) — skipping the iGPU metrics"
  else
    apt install -y intel-gpu-tools python3

    cat > /usr/local/sbin/igpu-metrics << 'EOF'
#!/usr/bin/python3
# installed by install-exporters.sh --igpu: Intel iGPU metrics from intel_gpu_top
# every 15 s, as Prometheus text for Alloy's textfile collector.
import glob, json, os, re, subprocess, sys, tempfile, time

DIR = "/var/lib/node-textfile"
OUT = os.path.join(DIR, "igpu.prom")
SECONDS = 15


def rc6_file():
    # the kernel's RC6 counter; intel_gpu_top's own rc6 reads 0 on some kernels
    for card in sorted(glob.glob("/sys/class/drm/card[0-9]*")):
        try:
            if open(f"{card}/device/vendor").read().strip() != "0x8086":
                continue
        except OSError:
            continue
        for f in (f"{card}/gt/gt0/rc6_residency_ms", f"{card}/power/rc6_residency_ms"):
            if os.path.exists(f):
                return f
    return None


class Rc6:
    def __init__(self):
        self.file, self.last = rc6_file(), None

    def percent(self):
        """RC6 share of the time since the previous call, or None."""
        if not self.file:
            return None
        try:
            now = (time.monotonic() * 1000, int(open(self.file).read()))
        except (OSError, ValueError):
            return None
        last, self.last = self.last, now
        if not last or now[0] <= last[0]:
            return None
        return min(100.0, max(0.0, (now[1] - last[1]) * 100 / (now[0] - last[0])))


def write(lines):
    fd, tmp = tempfile.mkstemp(dir=DIR, prefix=".igpu.prom.")
    with os.fdopen(fd, "w") as f:
        f.write("\n".join(lines) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, OUT)


def metrics(s, rc6=None):
    out = ["igpu_metrics_up 1"]
    for engine, v in sorted(s.get("engines", {}).items()):
        if isinstance(v, dict) and "busy" in v:
            # "Render/3D/0" in older versions, "Render/3D" in newer ones
            name = re.sub(r"/0$", "", engine).replace('"', "")
            out.append(f'igpu_engine_busy_percent{{engine="{name}"}} {float(v["busy"]):.2f}')
    freq = s.get("frequency", {})
    for k in ("actual", "requested"):
        if k in freq:
            out.append(f"igpu_frequency_{k}_hertz {float(freq[k]) * 1e6:.0f}")
    if rc6 is not None:
        out.append(f"igpu_rc6_percent {rc6:.2f}")
    elif "value" in s.get("rc6", {}):
        out.append(f'igpu_rc6_percent {float(s["rc6"]["value"]):.2f}')
    power = s.get("power", {})
    if "GPU" in power:
        out.append(f'igpu_power_watts {float(power["GPU"]):.2f}')
    if "Package" in power:
        out.append(f'igpu_package_power_watts {float(power["Package"]):.2f}')
    return out


def main():
    os.makedirs(DIR, exist_ok=True)
    # line-buffered: a pipe would otherwise hold samples back until its buffer fills
    p = subprocess.Popen(["stdbuf", "-oL", "intel_gpu_top", "-J", "-s", str(SECONDS * 1000)],
                         stdout=subprocess.PIPE, text=True)
    dec, buf, rc6 = json.JSONDecoder(), "", Rc6()
    rc6.percent()
    for chunk in iter(lambda: p.stdout.read(1), ""):
        buf += chunk
        if chunk != "}":
            continue
        # the stream is "[ {sample}, {sample}, ..."; decode each sample once it's complete
        start = buf.find("{")
        if start < 0:
            continue
        try:
            sample, end = dec.raw_decode(buf, start)
        except json.JSONDecodeError:
            continue
        buf = buf[end:]
        write(metrics(sample, rc6.percent()))
    write(["igpu_metrics_up 0"])
    sys.exit(p.wait() or 1)


if __name__ == "__main__":
    main()
EOF
    chmod 755 /usr/local/sbin/igpu-metrics

    cat > /etc/systemd/system/igpu-metrics.service << 'EOF'
[Unit]
Description=Intel iGPU metrics for Alloy (intel_gpu_top, every 15 s)

[Service]
ExecStart=/usr/local/sbin/igpu-metrics
Restart=always
RestartSec=30
Nice=10

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable igpu-metrics
    systemctl restart igpu-metrics
    echo "iGPU metrics written every 15 s to ${TEXTFILE_DIR}/igpu.prom"
  fi
fi

echo ""
echo "=== Backup and snapshot age (hourly) ==="
# the newest sanoid snapshot per dataset and the newest Proxmox backup per guest (on each
# PBS storage; protected backups are kept by hand, not a schedule), as timestamps: the alerts
# SnapshotsStale and BackupStale compare them with now
cat > /usr/local/sbin/backup-age-metrics << 'EOF'
#!/usr/bin/env bash
# Writes backup-age.prom for Alloy's textfile collector (installed by install-exporters.sh)
set -uo pipefail
out=/var/lib/node-textfile/backup-age.prom
tmp=$(mktemp "$out.XXXXXX") || exit 1
{
  # sanoid's own (autosnap_…): a one-off snapshot (before a deployment, a restore) isn't a schedule
  echo "# HELP zfs_snapshot_newest_timestamp Creation time of the dataset's newest sanoid snapshot"
  echo "# TYPE zfs_snapshot_newest_timestamp gauge"
  if command -v zfs >/dev/null; then
    zfs list -Hp -t snapshot -o name,creation 2>/dev/null \
      | awk -F'\t' '$1 ~ /@autosnap_/ { split($1, a, "@"); if ($2 > n[a[1]]) n[a[1]] = $2 } END { for (d in n) printf "zfs_snapshot_newest_timestamp{dataset=\"%s\"} %d\n", d, n[d] }'
  fi
  # protected backups are ones kept by hand: a guest with only those has no schedule to watch
  echo "# HELP pve_backup_newest_timestamp Time of the guest's newest unprotected backup on a PBS storage"
  echo "# TYPE pve_backup_newest_timestamp gauge"
  if command -v pvesh >/dev/null; then
    node=$(hostname)
    for st in $(pvesm status --enabled 1 2>/dev/null | awk 'NR > 1 && $2 == "pbs" && $3 == "active" { print $1 }'); do
      timeout 120 pvesh get "/nodes/$node/storage/$st/content" --content backup --output-format json 2>/dev/null \
        | python3 -c '
import json, sys
st = sys.argv[1]; newest = {}
for b in json.load(sys.stdin):
    if b.get("protected") in (1, True, "1"):
        continue
    v = str(b.get("vmid", "")); t = int(b.get("ctime", 0))
    if v and t > newest.get(v, 0): newest[v] = t
for v, t in sorted(newest.items()): print(f"pve_backup_newest_timestamp{{storage=\"{st}\",vmid=\"{v}\"}} {t}")
' "$st"
    done
  fi
  echo "backup_age_metrics_last_run_timestamp $(date +%s)"
} > "$tmp" && chmod 644 "$tmp" && mv "$tmp" "$out" || rm -f "$tmp"
EOF
chmod 755 /usr/local/sbin/backup-age-metrics
cat > /etc/systemd/system/backup-age-metrics.service << 'EOF'
[Unit]
Description=Backup and snapshot age for Alloy (backup-age.prom)

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/backup-age-metrics
Nice=10
EOF
cat > /etc/systemd/system/backup-age-metrics.timer << 'EOF'
[Unit]
Description=Backup and snapshot age, hourly

[Timer]
OnBootSec=5min
OnUnitActiveSec=1h

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now backup-age-metrics.timer
systemctl start backup-age-metrics.service || true
echo "backup and snapshot age written hourly to ${TEXTFILE_DIR}/backup-age.prom"

# --- UPS metrics: every UPS this host's NUT server (upsd) serves, every 30 s; on a NUT client or
# a host without NUT it writes only its run time (a client's UPS is reported by its server)
cat > /usr/local/sbin/ups-metrics << 'EOF'
#!/usr/bin/env bash
# Writes ups.prom for Alloy's textfile collector (installed by install-exporters.sh)
set -uo pipefail
out=/var/lib/node-textfile/ups.prom
tmp=$(mktemp "$out.XXXXXX") || exit 1
{
  echo "# HELP ups_up 1 if NUT answers for the UPS with fresh data, 0 if not (driver or USB lost)"
  echo "# TYPE ups_up gauge"
  echo "# HELP ups_on_battery 1 while the UPS runs on its battery (status OB)"
  echo "# TYPE ups_on_battery gauge"
  echo "# HELP ups_low_battery 1 when the UPS signals low battery (status LB): shutdown follows"
  echo "# TYPE ups_low_battery gauge"
  echo "# HELP ups_replace_battery 1 when the UPS asks for a new battery (status RB)"
  echo "# TYPE ups_replace_battery gauge"
  if command -v upsc >/dev/null; then
    for ups in $(upsc -l localhost 2>/dev/null); do
      [[ "$ups" =~ ^[A-Za-z0-9_.-]+$ ]] || continue
      if ! data=$(timeout 10 upsc "$ups@localhost" 2>/dev/null) || [[ -z "$data" ]]; then
        echo "ups_up{ups=\"$ups\"} 0"; continue
      fi
      echo "ups_up{ups=\"$ups\"} 1"
      awk -v u="$ups" -F': ' '
        $1 == "ups.status"      { n = split($2, f, " "); for (i = 1; i <= n; i++) st[f[i]] = 1 }
        $1 == "battery.charge"  && $2 ~ /^[0-9.]+$/ { printf "ups_battery_charge_percent{ups=\"%s\"} %s\n", u, $2 }
        $1 == "battery.runtime" && $2 ~ /^[0-9.]+$/ { printf "ups_battery_runtime_seconds{ups=\"%s\"} %s\n", u, $2 }
        $1 == "ups.load"        && $2 ~ /^[0-9.]+$/ { printf "ups_load_percent{ups=\"%s\"} %s\n", u, $2 }
        $1 == "input.voltage"   && $2 ~ /^[0-9.]+$/ { printf "ups_input_voltage_volts{ups=\"%s\"} %s\n", u, $2 }
        END {
          printf "ups_on_battery{ups=\"%s\"} %d\n", u, ("OB" in st)
          printf "ups_low_battery{ups=\"%s\"} %d\n", u, ("LB" in st)
          printf "ups_replace_battery{ups=\"%s\"} %d\n", u, ("RB" in st)
        }' <<< "$data"
    done
  fi
  echo "ups_metrics_last_run_timestamp $(date +%s)"
} > "$tmp" && chmod 644 "$tmp" && mv "$tmp" "$out" || rm -f "$tmp"
EOF
chmod 755 /usr/local/sbin/ups-metrics
cat > /etc/systemd/system/ups-metrics.service << 'EOF'
[Unit]
Description=UPS state from NUT for Alloy (ups.prom)

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ups-metrics
# no start/finish lines every 30 s in the journal; its warnings and errors still are
LogLevelMax=notice
EOF
cat > /etc/systemd/system/ups-metrics.timer << 'EOF'
[Unit]
Description=UPS state from NUT, every 30 s

[Timer]
OnBootSec=1min
OnUnitActiveSec=30s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now ups-metrics.timer
systemctl start ups-metrics.service || true
echo "UPS state written every 30 s to ${TEXTFILE_DIR}/ups.prom"

echo ""
echo "=== Writing Alloy config ==="

mkdir -p /etc/alloy
# the push token: root and Alloy only, never in the config itself
if [ -n "${PUSH_TOKEN}" ]; then
  ( umask 077; printf '%s\n' "${PUSH_TOKEN}" > "${PUSH_TOKEN_FILE}.new" )
  chgrp alloy "${PUSH_TOKEN_FILE}.new" 2>/dev/null && chmod 640 "${PUSH_TOKEN_FILE}.new"
  mv -f "${PUSH_TOKEN_FILE}.new" "${PUSH_TOKEN_FILE}"
fi
AUTH=""
[ -s "${PUSH_TOKEN_FILE}" ] && AUTH="bearer_token_file = \"${PUSH_TOKEN_FILE}\""

cat > /etc/alloy/config.alloy << EOF
logging {
  level = "info"
}

// ── Metrics ──────────────────────────────────────────────────────────────────

prometheus.exporter.unix "local" {
  enable_collectors  = ["systemd", "processes", "hwmon", "thermal_zone"]
  disable_collectors = ["nfs", "nfsd"]
  textfile {
    directory = "${TEXTFILE_DIR}"
  }
  systemd {
    unit_include = ".+\\\\.service"
  }
  // the guests' virtual interfaces (one tap/fw*/veth set per guest) are the guests' own business
  netdev {
    device_exclude = "^(lo|tap.*|fwbr.*|fwpr.*|fwln.*|veth.*|docker[0-9]+|br-.*|tailscale[0-9]*)$"
  }
}

prometheus.scrape "node" {
  targets         = prometheus.exporter.unix.local.targets
  forward_to      = [prometheus.relabel.node.receiver]
  scrape_interval = "15s"
}

prometheus.relabel "node" {
  forward_to = [prometheus.remote_write.central.receiver]
  // systemd: keep only the "failed" state (alerts use it); the other four states are noise
  rule {
    source_labels = ["__name__", "state"]
    regex         = "node_systemd_unit_state;(active|inactive|activating|deactivating)"
    action        = "drop"
  }
  // per-collector bookkeeping
  rule {
    source_labels = ["__name__"]
    regex         = "node_scrape_collector_.*"
    action        = "drop"
  }
  // network counters nothing uses (keeps bytes, packets, errors, drops, link state)
  rule {
    source_labels = ["__name__"]
    regex         = "node_network_(receive_(compressed|fifo|frame|multicast)|transmit_(compressed|fifo|colls|carrier))_total|node_network_(address_assign_type|carrier_changes_total|carrier_up_changes_total|carrier_down_changes_total|device_id|dormant|flags|iface_id|iface_link|iface_link_mode|name_assign_type|net_dev_group|protocol_type|transmit_queue_length|mtu_bytes)"
    action        = "drop"
  }
  rule {
    target_label = "job"
    replacement  = "proxmox-node-exporters"
  }
  rule {
    target_label = "host"
    replacement  = constants.hostname
  }
  rule {
    target_label = "instance"
    replacement  = constants.hostname
  }
}

prometheus.scrape "smartctl" {
  targets         = [{"__address__" = "localhost:9633"}]
  forward_to      = [prometheus.relabel.smartctl.receiver]
  scrape_interval = "300s"
  scrape_timeout  = "60s"
}

prometheus.relabel "smartctl" {
  forward_to = [prometheus.remote_write.central.receiver]
  rule {
    target_label = "job"
    replacement  = "proxmox-smartctl-exporters"
  }
  rule {
    target_label = "host"
    replacement  = constants.hostname
  }
  rule {
    target_label = "instance"
    replacement  = constants.hostname
  }
}

prometheus.remote_write "central" {
  endpoint {
    url = "${PROMETHEUS_URL}/api/v1/write"
    ${AUTH}
  }
}

// Alloy's own counters, for the log alerts: what it sent, what it dropped and why
prometheus.exporter.self "alloy" { }

prometheus.scrape "alloy" {
  targets         = prometheus.exporter.self.alloy.targets
  forward_to      = [prometheus.relabel.alloy.receiver]
  scrape_interval = "60s"
}

prometheus.relabel "alloy" {
  forward_to = [prometheus.remote_write.central.receiver]
  rule {
    source_labels = ["__name__"]
    regex         = "loki_(process_dropped_lines_total|write_(sent|dropped)_(bytes|entries)_total)"
    action        = "keep"
  }
  rule {
    target_label = "job"
    replacement  = "alloy"
  }
  rule {
    target_label = "host"
    replacement  = constants.hostname
  }
  rule {
    target_label = "instance"
    replacement  = constants.hostname
  }
}

// ── Logs ─────────────────────────────────────────────────────────────────────

loki.relabel "journal" {
  forward_to = []
  rule {
    source_labels = ["__journal__systemd_unit"]
    target_label  = "unit"
  }
  rule {
    source_labels = ["__journal_priority_keyword"]
    target_label  = "level"
  }
}

// per unit: at most 50 lines/s (bursts of 500); the rest is dropped and counted, so one noisy
// service can't flood Loki for every host
loki.process "journal" {
  forward_to = [loki.write.central.receiver]
  stage.limit {
    rate          = 50
    burst         = 500
    by_label_name = "unit"
    drop          = true
  }
}

loki.source.journal "local" {
  forward_to    = [loki.process.journal.receiver]
  relabel_rules = loki.relabel.journal.rules
  labels = {
    host = constants.hostname,
    job  = "journal",
  }
  max_age = "24h"
}

loki.write "central" {
  endpoint {
    url = "${LOKI_URL}/loki/api/v1/push"
    ${AUTH}
  }
}
EOF

systemctl restart alloy
systemctl enable alloy
echo "Alloy running — pushing metrics to ${PROMETHEUS_URL} and logs to ${LOKI_URL}"

echo ""
echo "=== Done ==="
echo "Verify:"
echo "  systemctl status alloy"
echo "  systemctl status smartctl_exporter"
echo "  curl http://localhost:12345/-/healthy"
if [ "${IGPU}" = 1 ]; then
  echo "  systemctl status igpu-metrics; cat ${TEXTFILE_DIR}/igpu.prom"
fi
