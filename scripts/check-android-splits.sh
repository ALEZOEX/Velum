#!/usr/bin/env bash
# Verify each variant independently and reject stale/incorrect version codes.
set -euo pipefail
if [[ $# != 4 || ! $1 =~ ^[1-9][0-9]{0,8}$ ]]; then
  echo "usage: $0 base-code version-name arm64.apk x86_64.apk" >&2
  exit 2
fi
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
tools="${ANDROID_HOME:?}/build-tools/${BUILD_TOOLS:-36.0.0}"
check() {
  local abi=$1 offset=$2 apk=$3 expected=$4 version=$5 info
  python3 -I "$root/scripts/check-android-apk.py" --release --abi "$abi" --dexdump "$tools/dexdump" "$apk"
  info=$("$tools/aapt" dump badging "$apk")
  grep -Fq "package: name='app.velum' versionCode='$((expected+offset))' versionName='$version' " <<<"$info"
  grep -Fxq "native-code: '$abi'" <<<"$info"
  if grep -q '^application-debuggable' <<<"$info"; then exit 1; fi
  printf '%s versionCode=%d\n' "$abi" "$((expected+offset))"
}
check arm64-v8a 2000 "$3" "$1" "$2"
check x86_64 4000 "$4" "$1" "$2"
