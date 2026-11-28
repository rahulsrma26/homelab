#!/usr/bin/env bats
# labber-host create on a real Proxmox host (pve-ci; tests/pve/run.sh): guest files in a local
# homelab-config signed like Forgejo's main. Every refusal leaves no guest and no firewall file;
# a created CT is in step with its file, its firewall file written first.

LH=/root/repo/labber/labber-host
CFG=/root/create-cfg
TPL=local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst
IDS="9221 9222 9223 9224 9225 9226 9227 9228 9229 9230"

lh() { bash "$LH" "$@"; }
nope() { if "$@"; then echo "unexpectedly true: $*" >&2; return 1; fi; }
gone() { [ ! -e "/etc/pve/lxc/$1.conf" ] && [ ! -e "/etc/pve/qemu-server/$1.conf" ] && [ ! -e "/etc/pve/firewall/$1.fw" ]; }
guest() {   # guest <id> [<key: value> lines…]: a CT file like export writes it, plus its firewall file
    local id=$1; shift
    { echo "#@ kind lxc"; echo "#@ template $TPL"
      printf '%s\n' "arch: amd64" "cores: 1" "hostname: mk$id" "memory: 256" \
          "net0: name=eth0,bridge=vmbr1,firewall=1,ip=dhcp,type=veth" "ostype: debian" \
          "rootfs: cipool,size=1G" "swap: 0" "unprivileged: 1" "$@"
    } > "$CFG/hosts/pve-ci/guests/$id.conf"
    printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\n\n[RULES]\nIN ACCEPT -source 192.0.2.20 -log nolog\n' > "$CFG/firewall/pve-ci/$id.fw"
}
sign() {
    git -C "$CFG" add -A
    git -C "$CFG" -c user.name=forgejo -c user.email=f@x -c gpg.format=ssh -c user.signingkey="$CFG.key" commit -S -qm "$1"
}

setup_file() {
    for id in $IDS; do pct stop "$id" >/dev/null 2>&1 || true; pct destroy "$id" --purge >/dev/null 2>&1 || true; rm -f "/etc/pve/firewall/$id.fw"; done
    rm -rf "$CFG" "$CFG.key" "$CFG.key.pub" /root/mkbind /root/create-state
    ssh-keygen -q -t ed25519 -N '' -f "$CFG.key"
    git init -qb main "$CFG"; git -C "$CFG" config uploadpack.allowFilter true
    mkdir -p "$CFG/hosts/pve-ci/guests" "$CFG/firewall/pve-ci" /root/mkbind
    printf 'repo=file://%s\nforgejo_key=%s\nhost=pve-ci\n' "$CFG" "$(cat "$CFG.key.pub")" > /root/create-fw.conf
    # the full one: description, a volume mount, a bind mount, raw lxc.* lines, mount options
    guest 9221 "# a test CT%3A made by labber-host create" "features: nesting=1" \
        "lxc.cgroup2.devices.allow: c 10:200 rwm" "lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file" \
        "mp0: cipool,mp=/opt/generated,backup=0,size=1G" "mp1: /root/mkbind,mp=/mnt/bind" "onboot: 0"
    sed -i 's/^rootfs: .*/rootfs: cipool,mountoptions=discard;noatime,size=2G/' "$CFG/hosts/pve-ci/guests/9221.conf"
    guest 9222; rm "$CFG/firewall/pve-ci/9222.fw"                          # no firewall file
    guest 9223; sed -i 's/^#@ kind lxc/#@ kind qemu/' "$CFG/hosts/pve-ci/guests/9223.conf"   # a VM without its image line
    guest 9224; sed -i 's|^#@ template .*|#@ template local:vztmpl/no-such-template.tar.zst|' "$CFG/hosts/pve-ci/guests/9224.conf"
    guest 9225 "mp0: /root/no-such-dir,mp=/mnt/x"                          # bind mount source missing
    guest 9226; sed -i 's/^rootfs: .*/rootfs: nostore,size=1G/' "$CFG/hosts/pve-ci/guests/9226.conf"
    guest 9227; sed -i 's/^cores: .*/cores: lots/' "$CFG/hosts/pve-ci/guests/9227.conf"   # pct create fails
    guest 9228                                                              # created and started
    guest 9230; sed -i '/^#@ template/d' "$CFG/hosts/pve-ci/guests/9230.conf"            # no template line
    sign "guests"
}

setup() { export LABBER_HOST_FWCONF=/root/create-fw.conf LABBER_HOST_STATE=/root/create-state; }

teardown_file() {
    for id in $IDS; do pct stop "$id" >/dev/null 2>&1 || true; pct destroy "$id" --purge >/dev/null 2>&1 || true; rm -f "/etc/pve/firewall/$id.fw"; done
    rm -rf "$CFG" "$CFG.key" "$CFG.key.pub" /root/mkbind /root/create-state /root/create-fw.conf
}

@test "refused before anything: no guest file, no firewall file, a VM without its image, a missing template or template line, a missing bind source, an unknown storage" {
    for c in "9229:no hosts/pve-ci/guests/9229.conf" "9222:no firewall/pve-ci/9222.fw" "9223:no \"#@ image" \
             "9224:pveam download local no-such-template.tar.zst" "9230:no \"#@ template" \
             "9225:bind mount /root/no-such-dir doesn't exist" "9226:storage nostore isn't active"; do
        id=${c%%:*}
        run lh --yes create "$id"
        [ "$status" -ne 0 ] || { echo "$id: not refused: $output"; false; }
        grep -qF -- "${c#*:}" <<< "$output" || { echo "$id: $output"; false; }
        gone "$id" || { echo "$id: something was left"; false; }
    done
}

@test "the plan is shown and asked: n leaves nothing" {
    run bash -c "echo n | bash $LH create 9221"
    [ "$status" -ne 0 ]
    grep -qF "pct create 9221 $TPL" <<< "$output"
    grep -qF -- "--mp0 cipool:1,mp=/opt/generated,backup=0" <<< "$output" || { echo "$output"; false; }
    grep -qF -- "--rootfs 'cipool:2,mountoptions=discard;noatime'" <<< "$output"
    grep -qF "lxc.mount.entry: /dev/net/tun" <<< "$output"
    grep -qF "written first, before the guest exists" <<< "$output"
    grep -qF "nothing changed" <<< "$output"
    gone 9221
}

@test "y, then n to starting: firewall file first, the CT created stopped and in step with its file" {
    run bash -c "printf 'y\nn\n' | bash $LH create 9221"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qF "guests diff 9221: in step" <<< "$output"
    [ "$(pct status 9221)" = "status: stopped" ]
    cmp /etc/pve/firewall/9221.fw "$CFG/firewall/pve-ci/9221.fw"
    # the firewall file is older than the guest
    [ "$(stat -c %Y /etc/pve/firewall/9221.fw)" -le "$(stat -c %Y /etc/pve/lxc/9221.conf)" ]
    head -1 /etc/pve/lxc/9221.conf | grep -qx "# a test CT%3A made by labber-host create"
    grep -qx "lxc.cgroup2.devices.allow: c 10:200 rwm" /etc/pve/lxc/9221.conf
    # and labber-host's own check agrees, from the signed repo
    run lh guests diff 9221
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qx "9221: in step" <<< "$output"
}

@test "an existing guest is refused, untouched" {
    echo "# changed here by hand" >> /etc/pve/firewall/9221.fw
    before=$(cat /etc/pve/lxc/9221.conf /etc/pve/firewall/9221.fw | md5sum)
    run lh --yes create 9221
    [ "$status" -ne 0 ]
    grep -qF "create never touches an existing guest" <<< "$output"
    [ "$(cat /etc/pve/lxc/9221.conf /etc/pve/firewall/9221.fw | md5sum)" = "$before" ]
}

@test "pct create failing: its firewall file taken back, no guest" {
    run lh --yes create 9227
    [ "$status" -ne 0 ]
    grep -qF "pct create failed" <<< "$output"
    gone 9227
}

@test "--yes: created and started" {
    run lh --yes create 9228
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(pct status 9228)" = "status: running" ]
    grep -qF "next: labber setup" <<< "$output"
}
