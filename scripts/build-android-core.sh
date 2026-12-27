#!/usr/bin/env bash
# Build the embedded engine from the pinned Go module, never from bin/sing-box.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$root/mobile"
tmp=$(mktemp -d)
tmp=$(realpath -- "$tmp")
# Go embeds local module replacements verbatim, even with -trimpath. Use a
# stable, module-relative name without storing generated code in the checkout.
alias_path=./.velum-android-modules
cleanup() {
  if [[ -L $alias_path && $(readlink -- "$alias_path") == "$tmp" ]]; then
    unlink -- "$alias_path"
  fi
  # copytree preserves read-only directory modes, even on a failed hash check.
  chmod -R u+w "$tmp"
  rm -rf -- "$tmp"
}
trap cleanup EXIT
# -T prevents ln from writing inside an existing directory. Never replace
# a simultaneous build or an unrelated file at the alias.
ln -sT -- "$tmp" "$alias_path" || { echo "Android module path already occupied in this checkout" >&2; exit 1; }
python3 -I "$root/scripts/android-engine-mod.py" "$alias_path"
# sing-box 1.12.12 links x/net/http2's original Transport.connPool.
tags=with_utls,with_gvisor,with_quic,with_clash_api,with_wireguard,http2legacy
if [[ ${1:-} == --test-geo ]]; then
  # Use the same Xray / sing-box replacements as the shipped JNI engine.
  [[ ${VELUM_GEO_SNAPSHOTS:-} == /* && -d $VELUM_GEO_SNAPSHOTS ]] || {
    echo "Set VELUM_GEO_SNAPSHOTS to an absolute, reviewed snapshot directory" >&2
    exit 2
  }
  go test -mod=readonly -modfile="$tmp/mobile.mod" -tags "$tags,velum_overlay,geo_review" \
    -race -v -count=1 -run '^TestMobile(ReviewedSnapshots|GeoRejectedReplacement|GeoAndroidPrecedence|GeoSplitProfile)$' .
  exit
fi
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
  python3 -I "$root/scripts/android-engine-mod.py" "$tmp" --verify "$dest/libvelum.so"
  local exports method
  exports=$("$toolchain/llvm-nm" -D --defined-only "$dest/libvelum.so" | awk '$2 == "T" {print $3}')
  for method in setup geodata importGeodata wireGuardEndpoint endpoint prepare closeActive start routes close checkActive checkCandidate stopCheck; do
    grep -Fx "Java_app_velum_VpnEngine_$method" <<< "$exports"
  done
  grep -Fx JNI_OnLoad <<< "$exports"
}
build arm64-v8a arm64 aarch64-linux-android
build x86_64 amd64 x86_64-linux-android
