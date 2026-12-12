#!/bin/sh
# Build the opt-in lab only. No sing-box fetch, installed service or host network changes.
set -eu
ulimit -c 0
[ "$(uname -s)" = Linux ] && [ "$(id -u)" != 0 ] || {
    echo 'Run as an ordinary Linux user' >&2
    exit 1
}
case "${VELUM_WG_CORE:-}" in
    /*) test -x "$VELUM_WG_CORE" ;;
    *) echo 'Set VELUM_WG_CORE to a trusted absolute sing-box path' >&2; exit 1 ;;
esac
cd "$(dirname "$0")/../daemon"
work=$(mktemp -d)
trap 'rm -f -- "$work/lab.test"; rmdir -- "$work"' EXIT
GOWORK=off GOPROXY=off GONOPROXY=none GOTOOLCHAIN=local GOMAXPROCS=2 go test -mod=readonly -tags wireguardlab \
    -c -o "$work/lab.test" ./wireguardprofile
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin GOMAXPROCS=2 VELUM_WG_CORE="$VELUM_WG_CORE" \
    WG_HOST_NET="$(readlink /proc/self/ns/net)" WG_HOST_MNT="$(readlink /proc/self/ns/mnt)" \
    WG_HOST_PID="$(readlink /proc/self/ns/pid)" \
    timeout -s KILL 40s unshare --user --map-root-user --mount --net --pid --fork \
    --mount-proc --kill-child=KILL "$work/lab.test" -test.run '^TestWireGuardLab$' -test.v -test.timeout=30s
