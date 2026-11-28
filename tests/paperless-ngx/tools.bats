#!/usr/bin/env bats
# ./tools cron: one marked line in the crontab, on/off/status, other lines kept. Stubs stand in
# for crontab (a file), docker, systemctl and journalctl; run by run-tools.sh.

setup() {
    svc="$BATS_TEST_TMPDIR/svc dir"            # a space: the cron line must still work
    mkdir -p "$svc" "$BATS_TEST_TMPDIR/bin"
    cp "$BATS_TEST_DIRNAME/../../services/paperless-ngx/tools" "$svc/"
    touch "$svc/.env"
    export CRONTAB_FILE="$BATS_TEST_TMPDIR/crontab"
    stub crontab '
case "$1" in
  -l) [ -f "$CRONTAB_FILE" ] && cat "$CRONTAB_FILE" || { echo "no crontab for $(id -un)" >&2; exit 1; } ;;
  -r) rm -f "$CRONTAB_FILE" ;;
  -)  cat > "$CRONTAB_FILE" ;;
esac'
    stub docker 'exit 0'
    stub systemctl 'exit 0'
    stub journalctl 'echo "2026-01-02T03:30:05+0000 host paperless-duplicates[1]: 0 pair(s) at 95% or more, among 12 documents with text"'
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$BATS_TEST_TMPDIR/bin/$1"; chmod +x "$BATS_TEST_TMPDIR/bin/$1"; }
ours() { grep -c 'paperless-ngx tools: nightly duplicates' "$CRONTAB_FILE" || true; }

@test "cron on: one line at 03:30 that runs this folder's tools into the journal" {
    run "$svc/tools" cron on
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"on, 03:30 host time"* ]]
    [ "$(ours)" -eq 1 ]
    line=$(cat "$CRONTAB_FILE")
    [[ "$line" == "30 3 * * * "* ]]
    [[ "$line" == *'svc\ dir/tools duplicates 2>&1 | logger -t paperless-duplicates'* ]]
}

@test "cron on twice keeps one line; a new time replaces the old one" {
    "$svc/tools" cron on
    "$svc/tools" cron on
    [ "$(ours)" -eq 1 ]
    run "$svc/tools" cron on 22:05
    [ "$status" -eq 0 ]
    [ "$(ours)" -eq 1 ]
    grep -q '^5 22 \* \* \* ' "$CRONTAB_FILE"
}

@test "cron on keeps other lines and replaces an older hand-made line for this folder" {
    printf '%s\n' '0 1 * * * /usr/local/bin/something' "30 3 * * *  $svc/tools duplicates 2>&1 | logger -t paperless-duplicates" > "$CRONTAB_FILE"
    "$svc/tools" cron on
    cat "$CRONTAB_FILE"
    grep -qx '0 1 \* \* \* /usr/local/bin/something' "$CRONTAB_FILE"
    [ "$(grep -c 'tools duplicates' "$CRONTAB_FILE")" -eq 1 ]
    [ "$(ours)" -eq 1 ]
}

@test "cron: state and the last runs; off removes only its line" {
    run "$svc/tools" cron
    [[ "$output" == *"off (./tools cron on)"* ]]
    echo '0 1 * * * /usr/local/bin/something' > "$CRONTAB_FILE"
    "$svc/tools" cron on 02:15
    run "$svc/tools" cron
    echo "$output"
    [[ "$output" == *"on, 02:15 host time"* ]]
    [[ "$output" == *"0 pair(s) at 95%"* ]]
    run "$svc/tools" cron off
    [[ "$output" == *"off"* ]]
    [ "$(ours)" -eq 0 ]
    grep -qx '0 1 \* \* \* /usr/local/bin/something' "$CRONTAB_FILE"
    run "$svc/tools" cron off
    [[ "$output" == *"already off"* ]]
}

@test "cron off with nothing else in the crontab removes it" {
    "$svc/tools" cron on
    "$svc/tools" cron off
    [ ! -f "$CRONTAB_FILE" ]
}

@test "cron on: a bad time is refused and nothing changes; a warning when Docker can't be used" {
    run "$svc/tools" cron on 25:00
    [ "$status" -eq 1 ]
    [[ "$output" == *"HH:MM"* ]]
    [ ! -f "$CRONTAB_FILE" ]
    stub docker 'exit 1'
    run "$svc/tools" cron on
    [ "$status" -eq 0 ]
    [[ "$output" == *"can't use Docker"* ]]
}
