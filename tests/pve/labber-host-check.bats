#!/usr/bin/env bats
# labber-host check on a real Proxmox host (pve-ci; tests/pve/run.sh): each FAIL and WARN provoked
# for real, then put right and read as ok. Read-only itself: the test makes and undoes the changes.

LH=/root/repo/labber/labber-host
CT=9201
KEY() { cat /root/chk-key.pub; }   # a throwaway key, made in setup_file

check() { run bash "$LH" check; }
line() { grep -qF -- "$1" <<< "$output" || { echo "missing line: $1"; echo "$output"; return 1; }; }
noline() { ! grep -qF -- "$1" <<< "$output" || { echo "unexpected line: $1"; echo "$output"; return 1; }; }

setup_file() {
    # the host's firewall on (SSH stays open), with an admin IP set, as on a real host
    printf '[OPTIONS]\nenable: 1\n\n[IPSET admin]\n192.0.2.20\n\n[RULES]\nIN ACCEPT -p tcp -dport 22 -log nolog\n' > /etc/pve/firewall/cluster.fw
    pve-firewall restart >/dev/null 2>&1 || true
    for _ in $(seq 30); do pve-firewall status | grep -q 'enabled/running' && break; sleep 1; done
    pct create "$CT" local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst --hostname chk --storage cipool \
        --rootfs cipool:2 --memory 128 --unprivileged 1 --net0 name=eth0,bridge=vmbr1,firewall=1,ip=dhcp >/dev/null
    printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\n\n[RULES]\nIN ACCEPT -p icmp -log nolog\n' > "/etc/pve/firewall/$CT.fw"
    zfs create cipool/chk && zfs create cipool/chk/child
    useradd -m -s /bin/sh chkrep
    ssh-keygen -q -t ed25519 -N '' -C chk -f /root/chk-key
    echo -n 'chk-passphrase-12345' > /root/chk.key
    zfs create -o encryption=on -o keyformat=passphrase -o keylocation=file:///root/chk.key cipool/chkenc
}

teardown_file() {
    pct destroy "$CT" --purge >/dev/null 2>&1 || true
    rm -f "/etc/pve/firewall/$CT.fw" /etc/ssh/sshd_config.d/99-chk.conf /root/chk.key /root/chk-key /root/chk-key.pub /var/lib/labber-host/chk.sanoid-paused
    zfs load-key cipool/chkenc >/dev/null 2>&1 || true
    zfs destroy -r cipool/chk >/dev/null 2>&1 || true; zfs destroy -r cipool/chkenc >/dev/null 2>&1 || true
    userdel -r chkrep >/dev/null 2>&1 || true; pveum user delete chk@pve >/dev/null 2>&1 || true
    systemctl start sanoid.timer >/dev/null 2>&1 || true
    rm -f /etc/pve/firewall/cluster.fw; pve-firewall restart >/dev/null 2>&1 || true
}

@test "check: the host firewall and every NIC through its firewall" {
    check
    line "ok    host firewall: running"
    line "ok    cluster.fw: enabled"
    line "ok    cluster.fw: an admin IP set with entries"
    noline "CT $CT: net0"
    pct set "$CT" --net0 name=eth0,bridge=vmbr1,firewall=0,ip=dhcp
    check
    pct set "$CT" --net0 name=eth0,bridge=vmbr1,firewall=1,ip=dhcp
    line "FAIL  CT $CT: net0 without firewall=1"
    [ "$status" -eq 1 ]
}

@test "check: the guest's firewall file: missing, learn mode, not enabled" {
    mv "/etc/pve/firewall/$CT.fw" /root/chk.fw
    check; line "WARN  CT $CT: no firewall file"
    printf '[OPTIONS]\nenable: 1\n\n[RULES]\nIN ACCEPT -log info\n' > "/etc/pve/firewall/$CT.fw"
    check; line "WARN  CT $CT: firewall in learn mode"
    printf '[OPTIONS]\nenable: 0\n\n[RULES]\nIN ACCEPT -p icmp\n' > "/etc/pve/firewall/$CT.fw"
    check; line "FAIL  CT $CT: its firewall file isn't enabled"
    mv /root/chk.fw "/etc/pve/firewall/$CT.fw"
    check; noline "CT $CT:"
}

@test "check: delegated ZFS rights: send,hold,release ok, more is a FAIL, inherited ones counted once" {
    zfs allow -u chkrep send,hold,release cipool/chk
    check
    line "ok    ZFS: chkrep may hold,release,send on cipool/chk"
    noline "on cipool/chk/child"
    zfs allow -u chkrep destroy,mount cipool/chk
    check
    line "FAIL  ZFS: chkrep may destroy,mount on cipool/chk"
    zfs unallow -u chkrep destroy,mount cipool/chk
}

@test "check: a delegated user's SSH keys must carry from= and restrict" {
    mkdir -p /home/chkrep/.ssh
    echo "from=\"192.0.2.19\",restrict $(KEY)" > /home/chkrep/.ssh/authorized_keys
    check; line "ok    ZFS: chkrep's SSH keys limited"
    KEY >> /home/chkrep/.ssh/authorized_keys
    check; line "FAIL  ZFS: chkrep's SSH keys aren't all limited"
}

@test "check: an encryption key not loaded is a FAIL" {
    check; noline "keys not loaded"
    zfs unmount cipool/chkenc && zfs unload-key cipool/chkenc
    check
    zfs load-key cipool/chkenc >/dev/null && zfs mount cipool/chkenc
    line "FAIL  ZFS: keys not loaded: cipool/chkenc"
}

@test "check: Proxmox users: no permissions, read-only, more" {
    pveum user add chk@pve >/dev/null
    check; line "WARN  Proxmox: user chk@pve has no permissions"
    pveum acl modify / --users chk@pve --roles PVEAuditor
    check; line "ok    Proxmox: chk@pve is read-only (PVEAuditor on /)"
    pveum acl modify /vms --users chk@pve --roles PVEVMAdmin
    check; line "WARN  Proxmox: chk@pve has PVEVMAdmin on /vms"
    pveum user delete chk@pve
}

@test "check: sshd allowing passwords is a FAIL" {
    echo 'PasswordAuthentication yes' > /etc/ssh/sshd_config.d/00-chk.conf
    check
    rm -f /etc/ssh/sshd_config.d/00-chk.conf
    line "FAIL  sshd: passwordauthentication is yes, not no"
}

@test "check: sanoid stopped with no deployment is a FAIL; paused for one is ok" {
    systemctl cat sanoid.timer >/dev/null 2>&1 || skip "no sanoid on this host"
    systemctl stop sanoid.timer
    check; line "FAIL  sanoid.timer: stopped and no deployment holds it"
    mkdir -p /var/lib/labber-host && touch /var/lib/labber-host/chk.sanoid-paused
    check; line "ok    sanoid.timer: paused for a deployment"
    rm -f /var/lib/labber-host/chk.sanoid-paused; systemctl start sanoid.timer
    check; line "ok    sanoid.timer: active"
}

@test "export: a rebuilt guest with the same settings exports the same (new MAC, new volume, a snapshot)" {
    local id=9202 vm=9203 a b
    mk() { pct create "$id" local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst --hostname exp --storage cipool \
               --rootfs cipool:2 --mp0 cipool:1,mp=/data --memory 256 --unprivileged 1 \
               --net0 name=eth0,bridge=vmbr1,firewall=1,ip=dhcp >/dev/null
           qm create "$vm" --name expvm --memory 256 --net0 virtio,bridge=vmbr1,firewall=1 --scsi0 cipool:1 >/dev/null; }
    mk
    pct snapshot "$id" before >/dev/null
    a=$(bash "$LH" export "$id"; bash "$LH" export "$vm")
    pct destroy "$id" --purge >/dev/null; qm destroy "$vm" --purge >/dev/null
    mk
    b=$(bash "$LH" export "$id"; bash "$LH" export "$vm")
    pct destroy "$id" --purge >/dev/null; qm destroy "$vm" --purge >/dev/null
    [ "$a" = "$b" ] || { diff <(echo "$a") <(echo "$b"); return 1; }
    grep -qx '#@ kind lxc' <<< "$a"; grep -qx '#@ kind qemu' <<< "$a"
    grep -qx 'rootfs: cipool,size=2G' <<< "$a"; grep -qx 'mp0: cipool,mp=/data,size=1G' <<< "$a"
    grep -qx 'net0: virtio,bridge=vmbr1,firewall=1' <<< "$a"
    ! grep -qiE 'hwaddr|digest|vmgenid|smbios1|meta:|parent|snaptime|subvol-|vm-[0-9]+-disk' <<< "$a" || false
}

@test "export: an unknown guest is an error" {
    run bash "$LH" export 9299
    [ "$status" -ne 0 ]
    [[ "$output" == *"no guest 9299"* ]]
}
