#!/usr/bin/env bash
# Build the embedded engine from the pinned Go module, never from bin/sing-box.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$root/mobile"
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
  CC="$cc" GOOS=android GOARCH="$arch" CGO_ENABLED=1 go build -mod=readonly -trimpath \
    -tags with_utls,with_gvisor,with_quic,with_clash_api -buildmode=c-shared \
    -ldflags '-s -w -checklinkname=0 -X github.com/sagernet/sing-box/constant.Version=1.12.12 -extldflags=-Wl,-z,max-page-size=16384' \
    -o "$dest/libvelum.so" .
  "$toolchain/llvm-nm" -D "$dest/libvelum.so" | grep ' T Java_app_velum_VpnEngine_start$'
}
build arm64-v8a arm64 aarch64-linux-android
build x86_64 amd64 x86_64-linux-android
