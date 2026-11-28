#!/usr/bin/env bats
# labber-host image and create for VMs on a real Proxmox host (pve-ci; tests/pve/run.sh): Debian's
# real cloud image, guest files in a local homelab-config signed like Forgejo's main. Every refusal
# leaves no guest and no firewall file; a created VM has had its first boot (cloud-init: the admin
# and its key, the address, the guest agent), cloud-init is off inside and gone from its config,
# and it's in step with its file. Two first boots, nested: ~15 min.

LH=/root/repo/labber/labber-host
CFG=/root/createvm-cfg
NET="${PVE_CI_NET:?set by tests/pve/run.sh: the test bridge /24 prefix, e.g. 192.0.2}"
DNS=$(awk '/^nameserver/ {print $2; exit}' /etc/resolv.conf)   # the test bridge has none of its own
IDS="9241 9242 9243 9244 9245 9246 9247 9248"

lh() { bash "$LH" "$@"; }
contents() { pvesh get /storage/local --output-format json | jq -r .content | tr , '\n' | sort | paste -sd, -; }   # in any order
gone() { [ ! -e "/etc/pve/qemu-server/$1.conf" ] && [ ! -e "/etc/pve/firewall/$1.fw" ]; }
img() { cat /root/createvm-image; }
vm() {   # vm <id> [<key: value> lines…]: a VM file like export writes it, plus its firewall file
    local id=$1; shift
    { echo "#@ kind qemu"; echo "#@ image $(img)"; echo "#@ ip $NET.${id#92}/24"; echo "#@ gw $NET.1"; echo "#@ dns $DNS"
      # the usual VM shape: balloon, cpu host, one socket, no NUMA, onboot
      printf '%s\n' "agent: 1" "balloon: 768" "boot: order=virtio0" "cores: 1" "cpu: host" "memory: 1024" "name: vm$id" \
          "net0: virtio,bridge=vmbr1,firewall=1" "numa: 0" "onboot: 1" "ostype: l26" "scsihw: virtio-scsi-single" "sockets: 1" \
          "virtio0: cipool,discard=on,iothread=1,size=4G" "$@"
    } > "$CFG/hosts/pve-ci/guests/$id.conf"
    printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\n\n[RULES]\nIN ACCEPT -source %s.1 -p tcp -dport 22 -log nolog\n' "$NET" > "$CFG/firewall/pve-ci/$id.fw"
}
edit() { local id=$1; shift; sed -i "$@" "$CFG/hosts/pve-ci/guests/$id.conf"; }
sign() {
    git -C "$CFG" add -A
    git -C "$CFG" -c user.name=forgejo -c user.email=f@x -c gpg.format=ssh -c user.signingkey="$CFG.key" commit -S -qm "$1"
}
clean() {
    for id in $IDS; do qm stop "$id" --skiplock 1 >/dev/null 2>&1 || true; qm destroy "$id" --purge >/dev/null 2>&1 || true; rm -f "/etc/pve/firewall/$id.fw"; done
}

# pve-ci masquerades its test bridge itself: with the Proxmox firewall on (another test file may
# leave it so), a VM's way out through its firewall bridge needs its own conntrack zone (Proxmox's
# docs, "Masquerading (NAT) with iptables"); hosts whose guests sit behind a router need nothing
ZONE=(PREROUTING -i fwbr+ -j CT --zone 1)

setup_file() {
    clean
    iptables -t raw -C "${ZONE[@]}" 2>/dev/null || iptables -t raw -I "${ZONE[@]}"
    rm -rf "$CFG" "$CFG.key" "$CFG.key.pub" /root/createvm-state /root/vmkey /root/vmkey.pub /root/fakeimg
    ssh-keygen -q -t ed25519 -N '' -f "$CFG.key"; ssh-keygen -q -t ed25519 -N '' -f /root/vmkey
    git init -qb main "$CFG"; git -C "$CFG" config uploadpack.allowFilter true
    mkdir -p "$CFG/hosts/pve-ci/guests" "$CFG/firewall/pve-ci"
    printf 'repo=file://%s\nforgejo_key=%s\nhost=pve-ci\nvm_admin=tadmin\nvm_keys=/root/vmkey.pub\n' "$CFG" "$(cat "$CFG.key.pub")" > /root/createvm-fw.conf
}

setup() { export LABBER_HOST_FWCONF=/root/createvm-fw.conf LABBER_HOST_STATE=/root/createvm-state; }

teardown_file() {
    clean
    iptables -t raw -D "${ZONE[@]}" 2>/dev/null || true
    [[ -f /root/fakeimg.pid ]] && kill "$(cat /root/fakeimg.pid)" 2>/dev/null || true
    rm -rf "$CFG" "$CFG.key" "$CFG.key.pub" /root/createvm-state /root/createvm-fw.conf /root/vmkey /root/vmkey.pub /root/fakeimg /root/fakeimg.pid
}

@test "image: n to the storage change leaves it; a file not matching Debian's checksum is deleted" {
    content=$(contents)
    if [[ ",$content," != *,import,* || ",$content," != *,snippets,* ]]; then
        run bash -c "echo n | bash $LH image local"
        [ "$status" -ne 0 ]; grep -qF "pvesm set local --content " <<< "$output"; grep -qF "nothing changed" <<< "$output"
        [ "$(contents)" = "$content" ]
    fi
    # a mirror of our own: its newest build's file doesn't match its SHA512SUMS
    mkdir -p /root/fakeimg/20990101-1
    echo "not an image" > /root/fakeimg/20990101-1/debian-13-generic-amd64-20990101-1.qcow2
    printf '%0128d  debian-13-generic-amd64-20990101-1.qcow2\n' 0 > /root/fakeimg/20990101-1/SHA512SUMS
    (cd /root/fakeimg && exec python3 -m http.server 8399 --bind 127.0.0.1 >/dev/null 2>&1) & echo $! > /root/fakeimg.pid
    for _ in $(seq 20); do curl -fs http://127.0.0.1:8399/ >/dev/null && break; sleep 0.5; done
    run env LABBER_HOST_IMAGE_BASE=http://127.0.0.1:8399 bash "$LH" --yes image local
    [ "$status" -ne 0 ]
    grep -qF "doesn't match Debian's checksum: deleted" <<< "$output" || { echo "$output"; false; }
    [ ! -e /var/lib/vz/import/debian-13-generic-amd64-20990101-1.qcow2 ]
    [ ! -e /var/lib/vz/import/debian-13-generic-amd64-20990101-1.qcow2.part ]
}

@test "image: the newest from Debian, checked; the storage gets import and snippets; a second run downloads nothing" {
    run lh --yes image local
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qF "checksum matches Debian's" <<< "$output"
    content=$(pvesh get /storage/local --output-format json | jq -r .content)
    [[ ",$content," == *,import,* && ",$content," == *,snippets,* ]]
    sed -n 's/^in a guest file: #@ image //p' <<< "$output" > /root/createvm-image
    [[ "$(img)" =~ ^local:import/debian-13-generic-amd64-[0-9]{8}-[0-9]+\.qcow2$ ]]
    [ -f "$(pvesm path "$(img)")" ]
    run lh --yes image local
    [ "$status" -eq 0 ]; grep -qF "already here: $(img)" <<< "$output"

    # the guest files for the rest, now that the image's name is known
    vm 9241 "# a test VM%3A made by labber-host create"   # the full flow, by steps
    vm 9242; edit 9242 '/^#@ image/d'                    # no image line
    vm 9243; edit 9243 's|^#@ image .*|#@ image local:import/no-such.qcow2|'
    vm 9244; edit 9244 '/^#@ ip/d'                       # no address
    vm 9245; edit 9245 '/^agent:/d'                      # no guest agent
    vm 9246; edit 9246 's/size=4G/size=2G/'              # smaller than the image (3G)
    vm 9247 "ide2: local:iso/x.iso,media=cdrom"          # an installer
    vm 9248 "bios: ovmf" "machine: q35" "efidisk0: cipool,efitype=4m,pre-enrolled-keys=0,size=1M"   # UEFI
    sign "vms"
}

@test "refused before anything: no image line, the image missing, no address, no agent, a disk smaller than the image, a CD drive" {
    for c in "9242:no \"#@ image" "9243:labber-host image local" "9244:no \"#@ ip" "9245:needs \"agent: 1\"" \
             "9246:2G is smaller than the image" "9247:a CD drive"; do
        id=${c%%:*}
        run lh --yes create "$id"
        [ "$status" -ne 0 ] || { echo "$id: not refused: $output"; false; }
        grep -qF -- "${c#*:}" <<< "$output" || { echo "$id: $output"; false; }
        gone "$id" || { echo "$id: something was left"; false; }
    done
    # and without the admin in the firewall config
    sed '/^vm_/d' /root/createvm-fw.conf > /root/createvm-fw2.conf
    run env LABBER_HOST_FWCONF=/root/createvm-fw2.conf bash "$LH" --yes create 9241
    rm -f /root/createvm-fw2.conf
    [ "$status" -ne 0 ]; grep -qF "needs vm_admin=" <<< "$output"; gone 9241
}

@test "the plan is shown and asked: n leaves nothing" {
    run bash -c "echo n | bash $LH create 9241"
    [ "$status" -ne 0 ]
    grep -qF -- "qm create 9241 --agent 1 --balloon 768 --boot order=virtio0 --cores 1 --cpu host" <<< "$output" || { echo "$output"; false; }
    grep -qF -- "--virtio0 cipool:0,import-from=$(img),discard=on,iothread=1" <<< "$output"
    grep -qF -- "--ide2 cipool:cloudinit --ciuser tadmin --sshkeys /root/vmkey.pub --ipconfig0 ip=$NET.41/24,gw=$NET.1 --nameserver $DNS" <<< "$output"
    grep -qF "qm disk resize 9241 virtio0 4G" <<< "$output"
    grep -qF "nothing changed" <<< "$output"
    gone 9241
}

@test "y, then n to starting: firewall first, the first boot, cloud-init gone, stopped and in step; then it boots as itself" {
    run bash -c "printf 'y\nn\n' | bash $LH create 9241"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qF "guests diff 9241: in step" <<< "$output"
    grep -qF "sudo passwd tadmin" <<< "$output"
    [ "$(qm status 9241)" = "status: stopped" ]
    cmp /etc/pve/firewall/9241.fw "$CFG/firewall/pve-ci/9241.fw"
    head -1 /etc/pve/qemu-server/9241.conf | grep -qx "# a test VM%3A made by labber-host create"
    [ -z "$(grep -E '^(ide2|cicustom|ciuser|sshkeys|ipconfig0|nameserver):' /etc/pve/qemu-server/9241.conf)" ]
    [ -z "$(pvesm list cipool | grep 'vm-9241-cloudinit')" ]
    run lh guests diff 9241
    [ "$status" -eq 0 ] || { echo "$output"; false; }

    # without cloud-init: its address, its admin with the key (SSH), the agent, cloud-init off
    qm start 9241
    for _ in $(seq 60); do ssh -i /root/vmkey -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=3 "tadmin@$NET.41" true 2>/dev/null && break; sleep 5; done
    run ssh -i /root/vmkey -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tadmin@$NET.41" \
        'hostname; test -e /etc/cloud/cloud-init.disabled && echo ci-off; systemctl is-active qemu-guest-agent; sudo -n true && echo sudo; df -BG --output=size / | tail -1'
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    echo "$output"
    grep -qx vm9241 <<< "$output"; grep -qx ci-off <<< "$output"; grep -qx active <<< "$output"; grep -qx sudo <<< "$output"
    [ "$(tail -1 <<< "$output" | tr -dc 0-9)" -ge 4 ]          # the root partition grew past the image's 3G
    qm stop 9241
}

@test "an existing guest is refused, untouched" {
    before=$(cat /etc/pve/qemu-server/9241.conf /etc/pve/firewall/9241.fw | md5sum)
    run lh --yes create 9241
    [ "$status" -ne 0 ]; grep -qF "create never touches an existing guest" <<< "$output"
    [ "$(cat /etc/pve/qemu-server/9241.conf /etc/pve/firewall/9241.fw | md5sum)" = "$before" ]
}

@test "--yes, UEFI (q35, OVMF, an EFI disk): created, in step, started" {
    qm destroy 9241 --purge >/dev/null                           # pve-ci's memory: one test VM at a time
    run lh --yes create 9248
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qF "guests diff 9248: in step" <<< "$output"
    [ "$(qm status 9248)" = "status: running" ]
    grep -qE '^efidisk0: cipool:' /etc/pve/qemu-server/9248.conf
}
