#!/bin/bash
# Needs cached Go modules, unprivileged user namespaces and 2048 sockets plus spare FDs.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -s) == Linux && $EUID != 0 ]] || exit 1
bench_dir=$(mktemp -d "$PWD/.udp-bench.XXXXXXXX")
trap 'rm -r -- "$bench_dir"' EXIT
export GOMAXPROCS=1 GOFLAGS=-p=1 GOPROXY=off GOTOOLCHAIN=local GOTELEMETRY=off
export GOCACHE="$bench_dir/cache" TMPDIR="$bench_dir"
nice -n 18 unshare --user --map-root-user --net --pid --fork --mount-proc --kill-child=KILL bash -euc '
    [[ $$ == 1 && $(readlink /proc/self/ns/net) != "$1" &&
       $(readlink /proc/self/ns/pid) != "$2" && $(readlink /proc/self/ns/user) != "$3" ]]
    [[ $(ip -o link show | cut -d: -f2) == " lo" ]]
    ip link set lo up
    python3 -IB - <<PY
import os
from pathlib import Path
import runpy
import shutil

core = runpy.run_path("scripts/build-desktop-core.py")
box = core["verified_copy"](Path(os.environ["TMPDIR"]), "box",
                            core["BOX"], core["VERSION"], core["CHECKSUM"])
core["linux_adapters"](box)
shutil.copyfile("patches/udp_lease_linux_test.go", box / "common/process/udp_lease_linux_test.go")
PY
    cd "$TMPDIR/box"
    go test -mod=readonly -c -o ../bench ./common/process
    exec ../bench -test.run=^$ -test.bench=^BenchmarkVelumUDPTable$ -test.benchtime=100ms
' bench "$(readlink /proc/self/ns/net)" "$(readlink /proc/self/ns/pid)" "$(readlink /proc/self/ns/user)"
