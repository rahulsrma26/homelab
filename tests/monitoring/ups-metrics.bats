#!/usr/bin/env bats
# ups-metrics, cut out of install-exporters.sh and run with a stubbed upsc: only the UPSes this
# host's upsd serves, the status flags, a UPS NUT has no data for. Run by run-backup-age.sh.

setup() {
    bin="$BATS_TEST_TMPDIR/bin"; mkdir -p "$bin"
    sed -n "/^cat > \/usr\/local\/sbin\/ups-metrics << 'EOF'$/,/^EOF$/p" \
        "$BATS_TEST_DIRNAME/../../services/monitoring/utils/install-exporters.sh" | sed '1d;$d' \
        | sed "s#/var/lib/node-textfile/ups.prom#$BATS_TEST_TMPDIR/ups.prom#" > "$bin/ups-metrics"
    chmod +x "$bin/ups-metrics"
    [ -s "$bin/ups-metrics" ]
    stub timeout 'shift; exec "$@"'
    export PATH="$bin:$PATH" T="$BATS_TEST_TMPDIR"
}

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$bin/$1"; chmod +x "$bin/$1"; }
prom() { grep -v '^#' "$BATS_TEST_TMPDIR/ups.prom"; }

# upsc -l localhost lists $T/list; upsc <ups>@localhost prints $T/<ups> (missing: "Data stale", rc 1)
fake_upsc() {
    stub upsc 'if [ "$1" = -l ]; then cat "$T/list" 2>/dev/null || { echo "Error: Connection failure" >&2; exit 1; }; else u=${1%@*}; [ -f "$T/$u" ] && cat "$T/$u" || { echo "Error: Data stale" >&2; exit 1; }; fi'
}

@test "on mains: online, charge, runtime, load, voltage" {
    fake_upsc; echo eaton > "$T/list"
    printf 'battery.charge: 100\nbattery.runtime: 2400\nups.load: 23\ninput.voltage: 236.0\nups.status: OL CHRG\ndevice.mfr: EATON\n' > "$T/eaton"
    ups-metrics; prom
    prom | grep -qx 'ups_up{ups="eaton"} 1'
    prom | grep -qx 'ups_on_battery{ups="eaton"} 0'
    prom | grep -qx 'ups_low_battery{ups="eaton"} 0'
    prom | grep -qx 'ups_replace_battery{ups="eaton"} 0'
    prom | grep -qx 'ups_battery_charge_percent{ups="eaton"} 100'
    prom | grep -qx 'ups_battery_runtime_seconds{ups="eaton"} 2400'
    prom | grep -qx 'ups_load_percent{ups="eaton"} 23'
    prom | grep -qx 'ups_input_voltage_volts{ups="eaton"} 236.0'
    prom | grep -q '^ups_metrics_last_run_timestamp [0-9]'
}

@test "on battery, then low battery; a replace-battery flag" {
    fake_upsc; echo cyberpower > "$T/list"
    printf 'battery.charge: 18\nups.status: OB DISCHRG LB RB\n' > "$T/cyberpower"
    ups-metrics; prom
    prom | grep -qx 'ups_on_battery{ups="cyberpower"} 1'
    prom | grep -qx 'ups_low_battery{ups="cyberpower"} 1'
    prom | grep -qx 'ups_replace_battery{ups="cyberpower"} 1'
}

@test "a UPS NUT has no data for: ups_up 0, no status lines; the others still reported" {
    fake_upsc; printf 'eaton\napc\n' > "$T/list"
    printf 'ups.status: OL\n' > "$T/apc"
    ups-metrics; prom
    prom | grep -qx 'ups_up{ups="eaton"} 0'
    run grep -c 'ups="eaton"' "$T/ups.prom"
    [ "$output" -eq 1 ]
    prom | grep -qx 'ups_up{ups="apc"} 1'
    prom | grep -qx 'ups_on_battery{ups="apc"} 0'
}

@test "no upsd here (a NUT client, or no NUT): only the run time" {
    fake_upsc
    ups-metrics; prom
    [ "$(prom | wc -l)" -eq 1 ]
    prom | grep -q '^ups_metrics_last_run_timestamp [0-9]'
    rm "$bin/upsc"; PATH="$bin:/usr/bin:/bin" ups-metrics
    [ "$(prom | wc -l)" -eq 1 ]
}

@test "an odd name from upsc -l is skipped, never written into a label" {
    fake_upsc; printf 'bad"name\n' > "$T/list"
    ups-metrics; prom
    ! grep -q 'bad' "$T/ups.prom" || false
}
