#!/usr/bin/env bash
# Installs gpu-switch on a Proxmox host: VMs that take turns on the same passed-through GPUs.
# Starting a spare VM shuts the main one down; when the spare stops, the main one starts again
# (README.md). Puts the hookscript into a storage's snippets, writes /etc/gpu-switch.conf and sets
# it as the hookscript of the main VM and each spare. Re-runnable (a new list replaces the old).
#   install.sh --main 1064 --spares "2064 1072" [--storage local] [--timeout 180] [--dry-run]
#   install.sh --remove [--dry-run]     the hookscript off every VM that has it, then its files
#   bash <(curl -fsSL https://raw.githubusercontent.com/rahulsrma26/homelab/refs/heads/main/scripts/gpu-switch/install.sh) --main … --spares …
set -euo pipefail

REF="${GPU_SWITCH_REF:-main}"   # the repo branch gpu-switch is downloaded from (main = passed CI)
SRC="https://raw.githubusercontent.com/rahulsrma26/homelab/refs/heads/$REF/scripts/gpu-switch/gpu-switch"
CONF=/etc/gpu-switch.conf
NAME=gpu-switch.sh

main="" spares="" storage=local timeout=180 dry=0 remove=0
usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "gpu-switch: $*" >&2; exit 1; }
while [[ $# -gt 0 ]]; do
    case "$1" in
        --main) main="${2:-}"; shift 2 ;;
        --spares) spares="${2:-}"; shift 2 ;;
        --storage) storage="${2:-}"; shift 2 ;;
        --timeout) timeout="${2:-}"; shift 2 ;;
        --dry-run) dry=1; shift ;;
        --remove) remove=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
done
[[ $EUID -eq 0 ]] || die "run as root (sudo -i first)"
if ! command -v qm >/dev/null || ! command -v pvesm >/dev/null; then die "not a Proxmox VE host (no qm/pvesm)"; fi
run() { if [[ $dry == 1 ]]; then echo "would run: $*"; else "$@" >/dev/null; fi; }   # a dry run shows each command
ours() { qm config "$1" 2>/dev/null | grep -qE "^hookscript: [^:]+:snippets/$NAME\$"; }

if [[ $remove == 1 ]]; then
    for id in $(qm list 2>/dev/null | awk 'NR>1 {print $1}'); do
        if ours "$id"; then run qm set "$id" --delete hookscript; if [[ $dry == 0 ]]; then echo "VM $id: hookscript removed"; fi; fi
    done
    for s in $(pvesm status --content snippets 2>/dev/null | awk 'NR>1 {print $1}'); do
        p=$(pvesm path "$s:snippets/$NAME" 2>/dev/null) || continue
        if [[ -e "$p" ]]; then run rm -f "$p"; fi
    done
    run rm -f "$CONF" /var/lib/node-textfile/gpu-switch.prom
    if [[ $dry == 0 ]]; then echo "gpu-switch removed"; fi; exit 0
fi

[[ "$main" =~ ^[0-9]+$ ]] || die "--main <vmid> is required (the VM that normally holds the GPUs)"
[[ -n "$spares" ]] || die "--spares \"<vmid> …\" is required (the VMs that borrow the GPUs)"
spares=$(tr ',' ' ' <<<"$spares" | xargs)   # "2064, 1072" → "2064 1072"
[[ " $spares " != *" $main "* ]] || die "VM $main can't be the main VM and a spare"
[[ "$timeout" =~ ^[0-9]+$ ]] || die "--timeout must be seconds"
for id in "$main" $spares; do
    [[ "$id" =~ ^[0-9]+$ ]] || die "not a VM id: $id"
    qm config "$id" >/dev/null 2>&1 || die "no VM $id on this host"
    if qm config "$id" | grep -q '^hookscript:' && ! ours "$id"; then
        die "VM $id already has another hookscript ($(qm config "$id" | sed -n 's/^hookscript: //p')): not replaced"
    fi
done

# the storage must hold snippets; add the content type if it doesn't (nothing else changes)
content=$(pvesh get "/storage/$storage" --output-format json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("content",""))') || die "no storage '$storage'"
if [[ ",$content," != *",snippets,"* ]]; then
    echo "storage $storage: adding the content type 'snippets' (has: $content)"
    run pvesm set "$storage" --content "$content,snippets"
fi
dest=$(pvesm path "$storage:snippets/$NAME")
here=$(dirname "$0")
if [[ $dry == 1 ]]; then echo "would install the hookscript to $dest"
else
    mkdir -p "$(dirname "$dest")"
    if [[ -f "$here/gpu-switch" ]]; then install -m 755 "$here/gpu-switch" "$dest"
    else curl -fsSL "$SRC" -o "$dest.new" && install -m 755 "$dest.new" "$dest" && rm -f "$dest.new"; fi
fi
conf_text="# gpu-switch (scripts/gpu-switch): the VM that normally holds the GPUs, the ones that borrow them
MAIN=$main
SPARES=\"$spares\"
SHUTDOWN_TIMEOUT=$timeout"
if [[ $dry == 1 ]]; then echo "would write $CONF:"; echo "$conf_text"; else echo "$conf_text" > "$CONF"; fi

# the hookscript on these VMs only: off any other VM that still has it from an earlier list
for id in $(qm list 2>/dev/null | awk 'NR>1 {print $1}'); do
    if [[ " $main $spares " != *" $id "* ]] && ours "$id"; then run qm set "$id" --delete hookscript; if [[ $dry == 0 ]]; then echo "VM $id: hookscript removed (no longer listed)"; fi; fi
done
for id in "$main" $spares; do run qm set "$id" --hookscript "$storage:snippets/$NAME"; done
echo "gpu-switch: main VM $main ($(qm config "$main" | sed -n 's/^name: //p')), spares: $spares; shutdown timeout ${timeout}s"
echo "Start a spare and the main VM shuts down; stop it and the main VM starts again. Log: journalctl -t gpu-switch"
