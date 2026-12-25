#!/usr/bin/env bash
# Build the embedded engine from the pinned Go module, never from bin/sing-box.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$root/mobile"
tmp=$(mktemp -d)
# copytree preserves read-only directory modes, even on a failed hash check.
trap 'chmod -R u+w "$tmp"; rm -rf -- "$tmp"' EXIT
python3 -I "$root/scripts/android-engine-mod.py" "$tmp"
# sing-box 1.12.12 links x/net/http2's original Transport.connPool.
tags=with_utls,with_gvisor,with_quic,with_clash_api,with_wireguard,http2legacy
if [[ ${1:-} == --test ]]; then
  # Test the actual private endpoint and peer state, without exporting them
  # to the app or modifying the shared module cache.
  endpoint="$tmp/sing-box/transport/wireguard"
  chmod u+w "$endpoint"
  cp testdata/wireguard_endpoint_test.go "$endpoint/velum_test.go"
  go vet -mod=readonly -modfile="$tmp/mobile.mod" -tags "$tags,velum_overlay" ./...
  go test -mod=readonly -modfile="$tmp/mobile.mod" -tags "$tags,velum_overlay" -race -count=1 \
    ./... github.com/sagernet/sing-box/transport/wireguard
  exit
fi
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
: "${sdk:?Set ANDROID_HOME to the Android SDK}"
toolchain="$sdk/ndk/28.2.13676358/toolchains/llvm/prebuilt/linux-x86_64/bin"
out="$root/app/android/app/src/main/jniLibs"
build() {
  local abi=$1 arch=$2 triple=$3
  local cc="$toolchain/${triple}26-clang"
  [[ -x $cc ]] || { echo "Missing NDK 28.2.13676358 compiler $cc" >&2; exit 1; }
  local dest="$out/$abi"
  mkdir -p "$dest"
  # sing-box 1.12.12 cmd/internal/build_libbox uses this Android-only linker flag
  # for its pidfd_android.go workaround (Go issue 70508).
  CC="$cc" GOOS=android GOARCH="$arch" CGO_ENABLED=1 go build -mod=readonly -modfile="$tmp/mobile.mod" -trimpath \
    -tags "$tags" -buildmode=c-shared \
    -ldflags '-s -w -checklinkname=0 -X github.com/sagernet/sing-box/constant.Version=1.12.12 -extldflags=-Wl,-z,max-page-size=16384,--no-undefined' \
    -o "$dest/libvelum.so" .
  go version -m "$dest/libvelum.so" | grep -F $'\tdep\tgithub.com/xtls/xray-core\t'
  go version -m "$dest/libvelum.so" | grep -F $'\tdep\tgithub.com/sagernet/wireguard-go\tv0.0.1-beta.7\t'
  local exports method
  exports=$("$toolchain/llvm-nm" -D --defined-only "$dest/libvelum.so" | awk '$2 == "T" {print $3}')
  for method in setup geodata wireGuardEndpoint endpoint prepare closeActive start routes close; do
    grep -Fx "Java_app_velum_VpnEngine_$method" <<< "$exports"
  done
  grep -Fx JNI_OnLoad <<< "$exports"
}
build arm64-v8a arm64 aarch64-linux-android
build x86_64 amd64 x86_64-linux-android
