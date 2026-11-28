#!/usr/bin/env bats
# install-exporters.sh's standby check, cut out and run with a stubbed lsblk: no power-mode check
# with a USB disk and no SATA/SAS hard disk. Run by run-backup-age.sh.

setup() {
    bin="$BATS_TEST_TMPDIR/bin"; mkdir -p "$bin"
    sed -n '/^# --- standby check$/,/^# --- end standby check$/p' \
        "$BATS_TEST_DIRNAME/../../services/monitoring/utils/install-exporters.sh" > "$BATS_TEST_TMPDIR/check.sh"
    grep -q 'POWERMODE_CHECK=' "$BATS_TEST_TMPDIR/check.sh"
    # lsblk -dno TRAN prints the 2nd column of $T/disks, -dno ROTA,TRAN both (lsblk's own layout)
    printf '#!/usr/bin/env bash\nif [ "$2" = TRAN ]; then awk "{print \\$2}" "%s/disks"; else awk "{printf \\"%%4s %%s\\\\n\\", \\$1, \\$2}" "%s/disks"; fi\n' \
        "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR" > "$bin/lsblk"
    chmod +x "$bin/lsblk"
    export PATH="$bin:$PATH"
}
mode() { printf '%s\n' "$@" > "$BATS_TEST_TMPDIR/disks"; source "$BATS_TEST_TMPDIR/check.sh"; echo "$POWERMODE_CHECK"; }

@test "a USB SSD next to NVMe: no power-mode check" {
    [ "$(mode '0 nvme' '0 nvme' '1 usb')" = never ]      # bridges often report a USB SSD as rotational
}
@test "a USB disk and an internal hard disk: the check stays" {
    [ "$(mode '0 nvme' '1 usb' '1 sata')" = standby ]
    [ "$(mode '1 usb' '1 sas')" = standby ]
}
@test "no USB disk: the check stays" {
    [ "$(mode '0 nvme' '0 sata' '0 sata')" = standby ]
}
