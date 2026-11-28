#!/usr/bin/env bats
# labber-host guests diff on a real Proxmox host (pve-ci; tests/pve/run.sh): a CT and a VM exported
# as their guest files, then drift made by hand. Each printed pct/qm set line, run, puts the guest
# back in step without changing its MAC.

LH=/root/repo/labber/labber-host
CT=9211 VM=9212
G=/root/guests

diffg() { run bash "$LH" guests diff --from "$G" "$@"; }
line() { grep -qF -- "$1" <<< "$output" || { echo "missing line: $1"; echo "$output"; return 1; }; }
mac_ct() { pct config "$CT" | grep -oE 'hwaddr=[0-9A-F:]{17}'; }
mac_vm() { qm config "$VM" | grep -oE 'virtio=[0-9A-F:]{17}'; }
apply() {   # run the printed set lines
    grep -E '^  (pct|qm) set ' <<< "$output" | while read -r l; do eval "$l" >/dev/null; done
}

setup_file() {
    pct create "$CT" local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst --hostname gd --storage cipool \
        --rootfs cipool:2 --memory 256 --unprivileged 1 --net0 name=eth0,bridge=vmbr1,firewall=1,ip=dhcp >/dev/null
    qm create "$VM" --name gdvm --memory 256 --net0 virtio,bridge=vmbr1,firewall=1 --scsi0 cipool:1 >/dev/null
    mkdir -p "$G"
    bash "$LH" export "$CT" > "$G/$CT.conf"; bash "$LH" export "$VM" > "$G/$VM.conf"
    # local holds ISOs (pve-ci's may not): a pretend installer there
    c=$(pvesh get /storage/local --output-format json | python3 -c 'import json,sys; print(json.load(sys.stdin)["content"])')
    [[ ",$c," == *,iso,* ]] || pvesm set local --content "$c,iso"
    mkdir -p /var/lib/vz/template/iso && head -c 1048576 /dev/zero > /var/lib/vz/template/iso/gd-installer.iso
}

teardown_file() {
    pct destroy "$CT" --purge >/dev/null 2>&1 || true; qm destroy "$VM" --purge >/dev/null 2>&1 || true
    rm -rf "$G" /var/lib/vz/template/iso/gd-installer.iso "/etc/pve/firewall/$CT.fw"
}

@test "guests diff: just exported, both in step (exit 0)" {
    diffg "$CT" "$VM"
    [ "$status" -eq 0 ]
    line "$CT: in step"; line "$VM: in step"
}

@test "guests diff: a changed setting → the set line; run, it's in step again" {
    pct set "$CT" --memory 512 --cores 2; qm set "$VM" --memory 512 >/dev/null
    diffg "$CT" "$VM"
    [ "$status" -eq 1 ]
    line "  pct set $CT --memory 256"; line "  pct set $CT --delete cores"; line "  qm set $VM --memory 256"
    apply
    diffg "$CT" "$VM"; [ "$status" -eq 0 ]
}

@test "guests diff: a NIC changed in the file → its set line keeps the guest's MAC" {
    local ct_mac vm_mac; ct_mac=$(mac_ct); vm_mac=$(mac_vm)
    sed -i 's/^net0: name=eth0,bridge=vmbr1,firewall=1,ip=dhcp/net0: name=eth0,bridge=vmbr1,firewall=1,ip=dhcp,rate=50/' "$G/$CT.conf"
    sed -i 's/^net0: virtio,bridge=vmbr1,firewall=1/net0: virtio,bridge=vmbr1,firewall=1,rate=50/' "$G/$VM.conf"
    diffg "$CT" "$VM"
    line "$ct_mac"; line "$vm_mac"
    apply
    diffg "$CT" "$VM"; [ "$status" -eq 0 ]
    [ "$(mac_ct)" = "$ct_mac" ]; [ "$(mac_vm)" = "$vm_mac" ]
}

@test "guests diff: what set can't change is 'needs rebuild'; disks 'needs a look'" {
    sed -i 's/^unprivileged: 1/unprivileged: 0/; s/^rootfs: cipool,size=2G/rootfs: cipool,size=4G/' "$G/$CT.conf"
    diffg "$CT"
    line "  needs rebuild: unprivileged is '1' here, '0' in the file"
    line "  needs a look (disk rootfs): here cipool,size=2G, in the file cipool,size=4G"
    ! grep -qE '^  pct set .*--(unprivileged|rootfs)' <<< "$output" || false
    sed -i 's/^unprivileged: 0/unprivileged: 1/; s/^rootfs: cipool,size=4G/rootfs: cipool,size=2G/' "$G/$CT.conf"
}

@test "guests diff: no file, not on this host, unknown" {
    mv "$G/$VM.conf" /root/vm.conf
    cp /root/vm.conf "$G/9299.conf"
    diffg
    line "$VM: no guest file (labber-host export $VM, then a PR)"
    line "9299: in the repo, not on this host"
    diffg 9298; line "9298: unknown"
    rm -f "$G/9299.conf"; mv /root/vm.conf "$G/$VM.conf"
}

@test "guests diff: a VM's installer still attached; a guest left closed" {
    qm set "$VM" --ide2 local:iso/gd-installer.iso,media=cdrom >/dev/null
    printf '[OPTIONS]\nenable: 1\n\n[RULES]\nIN DROP -log nolog # labber-host: closed for a deployment\n' > "/etc/pve/firewall/$CT.fw"
    diffg "$CT" "$VM"
    line "  an installer ISO is still attached (ide2: local:iso/gd-installer.iso)"
    line "  closed by labber-host"
    qm set "$VM" --delete ide2 >/dev/null; rm -f "/etc/pve/firewall/$CT.fw"
}

@test "host diff: sanoid.conf and host.fw the same but for comments and indentation are in step; a change shows" {
    local H=/root/hostfiles; mkdir -p "$H" /etc/sanoid
    [ -f /etc/sanoid/sanoid.conf ] && cp /etc/sanoid/sanoid.conf /root/sanoid.conf.orig
    printf '[cipool/x]\n\tuse_template = keep\n\n[template_keep]\n\thourly = 24\n\tdaily = 30\n\tautosnap = yes\n' > /etc/sanoid/sanoid.conf
    printf '# what od01 runs\n[cipool/x]\n  use_template=keep\n[template_keep]\n  hourly = 24   # a day\n  daily = 30\n  autosnap = yes\n' > "$H/sanoid.conf"
    printf '[OPTIONS]\nenable: 0\n' > /etc/pve/firewall/cluster.fw      # off: only to be found
    local hf="/etc/pve/nodes/$(hostname -s)/host.fw"; [ -f "$hf" ] && cp "$hf" /root/host.fw.orig
    printf '[RULES]\n\nIN ACCEPT -source 192.0.2.4 -p tcp -dport 8006 -log nolog # web UI\n' > "$hf"
    printf '[RULES]\nIN ACCEPT -source 192.0.2.4 -p tcp -dport 8006 -log nolog\n' > "$H/host.fw"
    run bash "$LH" host diff --from "$H"
    line "host.fw: in step"
    sed -i 's/192.0.2.4/192.0.2.5/' "$hf"
    run bash "$LH" host diff --from "$H"
    line "host.fw: differs"; line "  +IN ACCEPT -source 192.0.2.5 -p tcp -dport 8006 -log nolog"
    if [ -f /root/host.fw.orig ]; then mv /root/host.fw.orig "$hf"; else rm -f "$hf"; fi
    rm -f "$H/host.fw"
    printf '[OPTIONS]\nenable: 0\n' > /etc/pve/firewall/cluster.fw
    run bash "$LH" host diff --from "$H"
    rm -f /etc/pve/firewall/cluster.fw
    line "sanoid.conf: in step"; line "cluster.fw: not in the repo"
    [ "$status" -eq 0 ]
    sed -i 's/hourly = 24/hourly = 48/' /etc/sanoid/sanoid.conf
    run bash "$LH" host diff --from "$H"
    line "sanoid.conf: differs"; line "  -hourly = 24"; line "  +hourly = 48"
    [ "$status" -eq 1 ]
    rm -rf "$H"; if [ -f /root/sanoid.conf.orig ]; then mv /root/sanoid.conf.orig /etc/sanoid/sanoid.conf; else rm -f /etc/sanoid/sanoid.conf; fi
}
