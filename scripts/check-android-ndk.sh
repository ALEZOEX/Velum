#!/usr/bin/env bash
# Check both native builds in the already verified per-ABI release APKs.
# libflutter.so is distributed with Flutter and uses its own toolchain.
set -euo pipefail
if [[ $# != 2 || ! ${NDK_VERSION:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo 'Expected NDK_VERSION and the arm64-v8a and x86_64 release APKs' >&2
  exit 2
fi
ndk=${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to the pinned Android NDK}
reader="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-readelf"
if [[ ! -x "$reader" ]] || ! grep -Fxq "Pkg.Revision = $NDK_VERSION" "$ndk/source.properties"; then
  echo "Expected Android NDK $NDK_VERSION for Linux x64" >&2
  exit 1
fi

check_library() {
  local apk=$1 path=$2
  # In Android's ident note the last 64-byte field is the NDK build ID.
  # Require a single note. Never run or unpack code from the APK on disk.
  if ! unzip -p "$apk" "$path" | "$reader" -p .note.android.ident - |
    awk -v build="${NDK_VERSION##*.}" '
      /^\[ +c\] Android$/ { owners++ }
      /^\[ +58\] / { ids++; if ("id"$3 == "id"build && NF == 3) matched++ }
      END { exit !(owners == 1 && ids == 1 && matched == 1) }
    '; then
    echo "$path: missing or unexpected Android NDK build (expected $NDK_VERSION)" >&2
    return 1
  fi
}

for library in libvelum.so libcnativeapi.so; do
  check_library "$1" "lib/arm64-v8a/$library"
  check_library "$2" "lib/x86_64/$library"
done
echo "Verified both ABI splits use NDK $NDK_VERSION for JNI and Flutter native assets"
