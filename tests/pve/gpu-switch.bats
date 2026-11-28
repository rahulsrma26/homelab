#!/usr/bin/env bats
# scripts/gpu-switch on a real Proxmox host (pve-ci; tests/pve/run.sh): three tiny VMs without an
# OS (no KVM needed) take turns as the main VM and two spares. With no OS they ignore the ACPI
# shutdown, so the forced stop after the timeout is what parks the main VM.

MAIN=9101; A=9102; B=9103
T=/var/lib/node-textfile/gpu-switch.prom

vm() { qm create "$1" --name "$2" --memory 64 --cores 1 --kvm 0 >/dev/null; }
running() { qm status "$1" | grep -qx 'status: running'; }
wait_for() {   # wait_for <seconds> <command…>: until the command succeeds
    local n=$1; shift
    for _ in $(seq "$n"); do "$@" && return 0; sleep 1; done; return 1
}
stopped() { ! running "$1"; }
nope() { if "$@"; then echo "unexpectedly true: $*" >&2; return 1; fi; }
hook_of() { qm config "$1" | sed -n 's/^hookscript: //p'; }

setup_file() {
    for id in $MAIN $A $B 9104; do qm stop "$id" >/dev/null 2>&1 || true; qm destroy "$id" --purge >/dev/null 2>&1 || true; done
    vm $MAIN gs-main; vm $A gs-spare-a; vm $B gs-spare-b
    mkdir -p /var/lib/node-textfile
    # the snippets content type off, so install.sh has to add it
    pvesm set local --content "$(pvesh get /storage/local --output-format json | python3 -c 'import json,sys; print(",".join(c for c in json.load(sys.stdin)["content"].split(",") if c != "snippets"))')"
    rm -f /etc/gpu-switch.conf /var/lib/vz/snippets/gpu-switch.sh
    # a dry run first: what it printed, then what it left behind (should be nothing)
    bash /root/repo/scripts/gpu-switch/install.sh --main $MAIN --spares "$A, $B" --timeout 5 --dry-run > "$BATS_FILE_TMPDIR/dry.out" 2>&1
    { for id in $MAIN $A $B; do hook_of "$id"; done
      if [[ -e /etc/gpu-switch.conf ]]; then echo conf; fi
      if [[ -e /var/lib/vz/snippets/gpu-switch.sh ]]; then echo snippet; fi
      if pvesh get /storage/local --output-format json | grep -q snippets; then echo content; fi
    } > "$BATS_FILE_TMPDIR/dry.after"
    bash /root/repo/scripts/gpu-switch/install.sh --main $MAIN --spares "$A, $B" --timeout 5 >/dev/null
}

teardown_file() {
    for id in $MAIN $A $B 9104; do qm stop "$id" >/dev/null 2>&1 || true; qm destroy "$id" --purge >/dev/null 2>&1 || true; done
    rm -f /etc/gpu-switch.conf "$T"
}

@test "--dry-run: lists every change, each VM's hookscript line included; changes nothing" {
    grep -q "^would run: pvesm set local --content .*snippets$" "$BATS_FILE_TMPDIR/dry.out"
    for id in $MAIN $A $B; do grep -qx "would run: qm set $id --hookscript local:snippets/gpu-switch.sh" "$BATS_FILE_TMPDIR/dry.out"; done
    [ ! -s "$BATS_FILE_TMPDIR/dry.after" ]
}

@test "install: the config, the snippets content type, the hookscript on the main VM and both spares" {
    grep -qx "MAIN=$MAIN" /etc/gpu-switch.conf
    grep -qx "SPARES=\"$A $B\"" /etc/gpu-switch.conf
    pvesh get /storage/local --output-format json | grep -q snippets
    for id in $MAIN $A $B; do [ "$(hook_of $id)" = "local:snippets/gpu-switch.sh" ]; done
    [ -x /var/lib/vz/snippets/gpu-switch.sh ]
}

@test "a spare starts: the main VM is stopped first (forced after the timeout), the parked metric written" {
    qm start $MAIN; running $MAIN
    qm start $A
    running $A
    stopped $MAIN
    grep -q "gpu_switch_parked{vmid=\"$MAIN\",name=\"gs-main\",spare=\"$A\"} 1" "$T"
    journalctl -t gpu-switch --since "-2min" | grep -q "didn't shut down in 5s: stopping it"
}

@test "a second spare is refused while one holds the GPUs" {
    running $A
    run qm start $B
    [ "$status" -ne 0 ]
    stopped $B
    running $A
}

@test "the main VM is refused while a spare holds the GPUs" {
    run qm start $MAIN
    [ "$status" -ne 0 ]
    stopped $MAIN
}

@test "the spare stops: the main VM starts again, the metric is gone" {
    qm stop $A
    wait_for 60 running $MAIN
    [ ! -e "$T" ]
}

@test "the main VM was off before the spare: it stays off afterwards" {
    qm stop $MAIN; stopped $MAIN
    qm start $B; running $B
    qm stop $B
    sleep 15
    stopped $MAIN
}

@test "a re-run with a shorter list takes the hookscript off the VM no longer listed" {
    bash /root/repo/scripts/gpu-switch/install.sh --main $MAIN --spares "$A" --timeout 5 >/dev/null
    [ -z "$(hook_of $B)" ]
    [ "$(hook_of $A)" = "local:snippets/gpu-switch.sh" ]
    grep -qx "SPARES=\"$A\"" /etc/gpu-switch.conf
}

@test "a VM with another hookscript is left alone: refused, nothing changed" {
    vm 9104 gs-other
    printf '#!/bin/sh\nexit 0\n' > /var/lib/vz/snippets/other.sh; chmod +x /var/lib/vz/snippets/other.sh
    qm set 9104 --hookscript local:snippets/other.sh >/dev/null
    run bash /root/repo/scripts/gpu-switch/install.sh --main $MAIN --spares "$A 9104" --timeout 5
    [ "$status" -ne 0 ]
    [[ "$output" == *"already has another hookscript"* ]]
    [ "$(hook_of 9104)" = "local:snippets/other.sh" ]
    grep -qx "SPARES=\"$A\"" /etc/gpu-switch.conf
}

@test "--remove --dry-run: lists each VM's hookscript removal; changes nothing" {
    run bash /root/repo/scripts/gpu-switch/install.sh --remove --dry-run
    [ "$status" -eq 0 ]
    for id in $MAIN $A; do grep -qx "would run: qm set $id --delete hookscript" <<<"$output"; done
    nope grep -q "hookscript removed" <<<"$output"
    [ "$(hook_of $MAIN)" = "local:snippets/gpu-switch.sh" ]
    [ "$(hook_of $A)" = "local:snippets/gpu-switch.sh" ]
    [ -e /etc/gpu-switch.conf ]
    [ -e /var/lib/vz/snippets/gpu-switch.sh ]
}

@test "--remove: the hookscript off every VM that had it, its files gone; the other hookscript stays" {
    bash /root/repo/scripts/gpu-switch/install.sh --remove >/dev/null
    for id in $MAIN $A $B; do [ -z "$(hook_of $id)" ]; done
    [ "$(hook_of 9104)" = "local:snippets/other.sh" ]
    [ ! -e /etc/gpu-switch.conf ]
    [ ! -e /var/lib/vz/snippets/gpu-switch.sh ]
}
