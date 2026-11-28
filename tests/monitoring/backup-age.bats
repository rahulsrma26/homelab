#!/usr/bin/env bats
# backup-age-metrics, cut out of install-exporters.sh and run with stubs: sanoid snapshots only,
# the newest unprotected backup per guest. Run by run-backup-age.sh.

setup() {
    bin="$BATS_TEST_TMPDIR/bin"; mkdir -p "$bin"
    sed -n "/^cat > \/usr\/local\/sbin\/backup-age-metrics << 'EOF'$/,/^EOF$/p" \
        "$BATS_TEST_DIRNAME/../../services/monitoring/utils/install-exporters.sh" | sed '1d;$d' \
        | sed "s#/var/lib/node-textfile/backup-age.prom#$BATS_TEST_TMPDIR/backup-age.prom#" > "$bin/backup-age-metrics"
    chmod +x "$bin/backup-age-metrics"
    [ -s "$bin/backup-age-metrics" ]
    stub zfs "printf 'pool/data@autosnap_2026-01-02_00:00:00_daily\t200\npool/data@before-upgrade\t900\npool/data@autosnap_2026-01-01_00:00:00_daily\t100\n'"
    stub pvesm "printf 'Name Type Status Total Used Available %%\nlocal dir active 1 1 1 1%%\npbs-a pbs active 1 1 1 1%%\npbs-off pbs inactive 1 1 1 1%%\n'"
    stub pvesh 'echo "$*" >> '"$BATS_TEST_TMPDIR"'/pvesh.calls; cat '"$BATS_TEST_TMPDIR"'/content.json'
    stub timeout 'shift; exec "$@"'
    export PATH="$bin:$PATH"
}

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$bin/$1"; chmod +x "$bin/$1"; }
prom() { grep -v '^#' "$BATS_TEST_TMPDIR/backup-age.prom"; }

@test "snapshots: only sanoid's count, the newest per dataset" {
    echo '[]' > "$BATS_TEST_TMPDIR/content.json"
    backup-age-metrics
    prom
    prom | grep -qx 'zfs_snapshot_newest_timestamp{dataset="pool/data"} 200'
    prom | grep -q '^backup_age_metrics_last_run_timestamp [0-9]'
}

@test "backups: the newest per guest, only active PBS storages" {
    echo '[{"vmid":101,"ctime":10},{"vmid":101,"ctime":30},{"vmid":102,"ctime":20}]' > "$BATS_TEST_TMPDIR/content.json"
    backup-age-metrics
    prom
    prom | grep -qx 'pve_backup_newest_timestamp{storage="pbs-a",vmid="101"} 30'
    prom | grep -qx 'pve_backup_newest_timestamp{storage="pbs-a",vmid="102"} 20'
    [ "$(wc -l < "$BATS_TEST_TMPDIR/pvesh.calls")" -eq 1 ]
    grep -q 'storage/pbs-a/content' "$BATS_TEST_TMPDIR/pvesh.calls"
}

@test "backups: protected ones (kept by hand) don't count; a guest with only those is left out" {
    echo '[{"vmid":101,"ctime":10},{"vmid":101,"ctime":50,"protected":1},
           {"vmid":103,"ctime":40,"protected":1},{"vmid":104,"ctime":60,"protected":0}]' > "$BATS_TEST_TMPDIR/content.json"
    backup-age-metrics
    prom
    prom | grep -qx 'pve_backup_newest_timestamp{storage="pbs-a",vmid="101"} 10'
    ! prom | grep -q 'vmid="103"' || false
    prom | grep -qx 'pve_backup_newest_timestamp{storage="pbs-a",vmid="104"} 60'
}
