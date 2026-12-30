#!/usr/bin/env bash
# One fresh GitHub-hosted runner and one offline environment per archive scenario.
set -euo pipefail

[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   ${RUNNER_OS:-} == Linux && ${RUNNER_ARCH:-} == X64 &&
   ${GITHUB_EVENT_NAME:-} == workflow_dispatch && ${GITHUB_REPOSITORY:-} == ALEZOEX/Velum &&
   $EUID -ne 0 ]] || {
    echo 'Requires the hosted, non-root Velum Linux job.' >&2
    exit 2
}
case "${1:-}" in
    guard|guard-polkit|resolved|unguarded-split|split-recovery|dns-containment|boot|polkit|process-routing|desktop-ui) mode=$1 ;;
    *) echo 'Expected guard, guard-polkit, resolved, unguarded-split, split-recovery, dns-containment, boot, polkit, process-routing or desktop-ui.' >&2; exit 2 ;;
esac
[[ $# == 1 ]]
cd "${GITHUB_WORKSPACE:?}"
archive=velum-linux-x64.tar.gz
# Pin the filename too. A valid checksum for a different file is not proof.
(cd dist && sha256sum "$archive" | cmp - "$archive.sha256")
if [[ $mode == desktop-ui ]]; then
    # Each pass owns its descendants, display, config, network and mounts.
    # Only the last four passes open a tunnel
    # to another private netns. No device is opened until isolation is proven.
    for scenario in local subscription original jump traffic auto alias renamed; do
        timeout --kill-after=10s 240s unshare --user --map-root-user --mount --net --pid \
            --fork --mount-proc --kill-child=KILL env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin \
            HOST_NET="$(readlink /proc/self/ns/net)" HOST_MNT="$(readlink /proc/self/ns/mnt)" \
            HOME=/tmp/home XDG_RUNTIME_DIR=/run/ui VELUM_CONFIG_DIR=/tmp/config \
            VELUM_TOKEN_FILE=/run/ui/token bash -seu -- "$archive" "$scenario" <<'DESKTOP'
test "$$" = 1
test "$HOST_NET" != "$(readlink /proc/self/ns/net)"
test "$HOST_MNT" != "$(readlink /proc/self/ns/mnt)"
mount --make-rprivate /
if test "$2" = traffic || test "$2" = auto || test "$2" = alias || test "$2" = renamed; then
    test -c /dev/net/tun
    test "$(ip -o link | wc -l)" = 1
else
    if test -d /dev/net; then
        mount -t tmpfs -o size=32k,mode=0700 tmpfs /dev/net
    fi
    test ! -e /dev/net/tun
fi
mount -t tmpfs -o size=32m,mode=0700 tmpfs /run
mount -t tmpfs -o size=768m,mode=1777 tmpfs /tmp
umask 077
mkdir "$HOME" "$XDG_RUNTIME_DIR" "$VELUM_CONFIG_DIR"
printf '%064d\n' 0 > "$VELUM_TOKEN_FILE"
tar --no-same-owner -xzf "dist/$1" -C /tmp
case "$2" in
    local) set -- ;;
    subscription) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" ;;
    original) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" --subscription-original-json ;;
    jump) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" --subscription-jump ;;
    traffic) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" --subscription-traffic ;;
    auto) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" --subscription-traffic --subscription-auto ;;
    alias) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" --subscription-traffic --subscription-alias-refresh ;;
    renamed) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" --subscription-traffic --subscription-renamed-refresh ;;
    *) exit 2 ;;
esac
exec /usr/bin/python3 -IB scripts/test-linux-desktop-ui.py --bundle /tmp/bundle --diagnostic "$@"
DESKTOP
    done
    exit 0
fi
[[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]] || {
    echo 'Requires KVM for the hosted Linux VM job.' >&2
    exit 2
}
work=$(mktemp -d "${RUNNER_TEMP:?}/velum-guest.XXXXXXXX")
image=debian-13-genericcloud-amd64-20261217-2695.qcow2
digest=95353a3ba8480eb3560ccbb6cff82738d9d0fb066cc30fff9ce8d6978468f8cb82d5b935b8f150d3f481f33dba62be6b2236e7a79111e33569762269867a2e42
fetch() {
    curl -fsSL --retry 2 --proto '=https' --proto-redir '=https' --connect-timeout 12 \
        --max-time 180 --max-filesize "$3" --output "$2" "$1"
}
fetch "https://cloud.debian.org/images/cloud/trixie/20261217-2695/$image" "$work/$image" 650000000
check_image() {
    (cd "$work" && echo "$digest  $image" | sha512sum -c -)
}
check_image
if [[ $mode == process-routing ]]; then
    # Separate from the real Polkit prompt case. Install through the packaged
    # controller in a fresh guest, then send TCP and UDP from two user programs.
    command -v dart >/dev/null
    status=0
    python3 -IB scripts/test-linux-systemd-vm.py --image "$work/$image" \
        --gui-package "dist/$archive" --log "$work/guest.log" || status=$?
    check_image
    if [[ $status != 0 && -f $work/guest.log ]]; then
        LC_ALL=C grep -aoE '^(GUEST_EXIT:[0-9]+|  File "/mnt/velum-f2/recovery.py", line [0-9]+)' \
            "$work/guest.log" | tail -10 || true
    fi
    exit "$status"
fi
if [[ $mode == boot ]]; then
    # Keep one overlay across a real guest reboot. No NIC, shared directory,
    # package installation on the runner or manual service start on boot two.
    mkdir -p "$work/seed/bundle"
    cp "dist/$archive" "$work/seed/bundle/"
    cp scripts/testdata/linux-systemd-recovery.py "$work/seed/recovery.py"
    cp scripts/testdata/linux-service-boot.py "$work/seed/boot.py"
    printf 'instance-id: velum-boot\nlocal-hostname: velum-boot-disposable\n' > "$work/seed/meta-data"
    printf 'version: 2\nethernets: {}\n' > "$work/seed/network-config"
    cat > "$work/seed/user-data" <<'CLOUD'
#cloud-config
write_files:
  - path: /var/lib/cloud/scripts/per-boot/velum-boot
    permissions: '0700'
    content: |
      #!/bin/sh
      set -eu
      mkdir -p /mnt/velum-f2
      mount -o ro,nosuid,nodev /dev/sr0 /mnt/velum-f2
      echo no-host-network > /run/velum-f2-disposable
      systemctl mask --runtime --now serial-getty@ttyS0.service
      action=reboot
      if [ -f /root/velum-boot.json ]; then action=poweroff; fi
      status=0
      env VELUM_DISPOSABLE_VM=1 python3 -IB /mnt/velum-f2/boot.py > /dev/ttyS0 2>&1 || status=$?
      echo GUEST_EXIT:$status > /dev/ttyS0
      if [ "$status" != 0 ]; then action=poweroff; fi
      systemctl "$action"
CLOUD
    genisoimage -quiet -output "$work/seed.iso" -volid cidata -joliet -r "$work/seed"
    qemu-img create -q -f qcow2 -F qcow2 -b "$work/$image" "$work/disk.qcow2"
    status=0
    timeout -k 15s 480s qemu-system-x86_64 -accel kvm -cpu host -m 1024 -smp 2 \
        -display none -serial stdio -monitor none -nic none \
        -drive "file=$work/disk.qcow2,if=virtio,format=qcow2" \
        -drive "file=$work/seed.iso,media=cdrom,readonly=on" > "$work/guest.log" 2>&1 || status=$?
    check_image
    # Require both orderly phases and reject duplicate or extra guest exits.
    proof=$(LC_ALL=C grep -aE '^(VELUM_BOOT:|GUEST_EXIT:)' "$work/guest.log" | tr -d '\r' || true)
    if [[ $status != 0 || $proof != $'VELUM_BOOT:installed\nGUEST_EXIT:0\nVELUM_BOOT:autostart-once\nVELUM_BOOT:removed\nGUEST_EXIT:0' ]]; then
        echo "Guest boot proof failed (QEMU exit $status)." >&2
        LC_ALL=C grep -aoE '^  File "/mnt/velum-f2/(boot|recovery)\.py", line [0-9]+' "$work/guest.log" | tail -10 || true
        exit 1
    fi
    printf '%s\n' "$proof"
    exit 0
fi
# The Python wrapper validates every .deb against its embedded SHA-256
# before copying it into the seed. No Debian package runs on the runner.
pool=https://deb.debian.org/debian/pool/main
if [[ $mode == polkit || $mode == guard-polkit ]]; then
    command -v dart >/dev/null
    mkdir "$work/polkit"
    fetch "$pool/p/policykit-1/pkexec_126-2_amd64.deb" "$work/polkit/pkexec.deb" 2000000
fi
if [[ $mode == polkit ]]; then
    status=0
    python3 -IB scripts/test-linux-systemd-vm.py --image "$work/$image" \
        --polkit-package "dist/$archive" --polkit-debs "$work/polkit" --polkit-update \
        --log "$work/guest.log" || status=$?
    check_image
    if [[ -f $work/guest.log ]] && grep -aq '^VM Polkit echo disabled after prompt' "$work/guest.log"; then
        echo 'VM Polkit echo disabled after prompt'
    fi
    if [[ $status != 0 && -f $work/guest.log ]]; then
        # The guest redacts terminal data. Only expose fixed failure categories.
        LC_ALL=C grep -aoE '^(VM controller child exit: -?[0-9]+|GUEST_EXIT:[0-9]+|VELUM_SYSTEMD_RESULT:\{"success": false, "error": "[a-zA-Z]+", "line": [0-9]+\})' \
            "$work/guest.log" | tail -15 || true
    fi
    exit "$status"
fi
mkdir "$work/nft"
while read -r name path; do
    fetch "$pool/$path" "$work/nft/$name.deb" 2000000
done <<'PACKAGES'
libbsd0 libb/libbsd/libbsd0_0.12.2-2_amd64.deb
libedit2 libe/libedit/libedit2_3.1-20250104-1_amd64.deb
libjansson4 j/jansson/libjansson4_2.14-2+b3_amd64.deb
libmd0 libm/libmd/libmd0_1.1.0-2+b1_amd64.deb
libnftables1 n/nftables/libnftables1_1.1.3-1_amd64.deb
nftables n/nftables/nftables_1.1.3-1_amd64.deb
PACKAGES
options=()
if [[ $mode == guard-polkit ]]; then
    options+=(--guard-polkit --polkit-debs "$work/polkit")
elif [[ $mode != guard ]]; then
    mkdir "$work/resolved"
    fetch "$pool/s/systemd/systemd-resolved_257.13-1~deb13u1_amd64.deb" \
        "$work/resolved/systemd-resolved.deb" 2000000
    options+=(--resolved-debs "$work/resolved")
fi
if [[ $mode == unguarded-split ]]; then
    options+=(--probe-unguarded-split)
elif [[ $mode == split-recovery ]]; then
    options+=(--split-recovery)
elif [[ $mode == dns-containment ]]; then
    options+=(--dns-containment-matrix)
fi
status=0
python3 -IB scripts/test-linux-systemd-vm.py --image "$work/$image" \
    --guard-package "dist/$archive" --nft-debs "$work/nft" --log "$work/guest.log" \
    "${options[@]}" || status=$?
# Keep the console private. Report known fixture fields only, never raw profiles,
# command lines, environment data, logs of arbitrary services or API tokens.
if [[ -f $work/guest.log ]]; then
    LC_ALL=C grep -aE '^(DNS (bound socket |bound route |rule |default |split |just connected )|GUEST_EXIT:|  File "/mnt/velum-f2/[^"]+", line [0-9]+)' \
        "$work/guest.log" | cut -c1-400 | tail -65 || true
fi
check_image
exit "$status"
