#!/usr/bin/env bash
# One fresh GitHub-hosted runner and one offline guest per archive scenario.
set -euo pipefail

[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   ${RUNNER_OS:-} == Linux && ${RUNNER_ARCH:-} == X64 &&
   ${GITHUB_EVENT_NAME:-} == workflow_dispatch && ${GITHUB_REPOSITORY:-} == ALEZOEX/Velum &&
   $EUID -ne 0 && -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]] || {
    echo 'Requires the hosted, non-root Velum Linux VM job with KVM.' >&2
    exit 2
}
case "${1:-}" in
    guard|resolved|unguarded-split) mode=$1 ;;
    *) echo 'Expected guard, resolved or unguarded-split.' >&2; exit 2 ;;
esac
[[ $# == 1 ]]
cd "${GITHUB_WORKSPACE:?}"
archive=velum-linux-x64.tar.gz
(cd dist && sha256sum --strict -c "$archive.sha256")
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
# The Python wrapper validates every .deb against its embedded SHA-256
# before copying it into the seed. No Debian package runs on the runner.
pool=https://deb.debian.org/debian/pool/main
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
if [[ $mode != guard ]]; then
    mkdir "$work/resolved"
    fetch "$pool/s/systemd/systemd-resolved_257.13-1~deb13u1_amd64.deb" \
        "$work/resolved/systemd-resolved.deb" 2000000
    options+=(--resolved-debs "$work/resolved")
fi
if [[ $mode == unguarded-split ]]; then
    options+=(--probe-unguarded-split)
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
