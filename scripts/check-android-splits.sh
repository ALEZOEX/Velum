#!/usr/bin/env bash
# The four-argument check also runs on unsigned CI artifacts. After signing,
# supply trusted prior releases with --previous to check upgrade continuity.
set -euo pipefail
if [[ ($# != 4 && (($# != 7 && $# != 9) || $5 != --previous || -z $6 || -z $7)) ||
      ($# == 9 && ($8 != --previous-universal || -z $9)) ||
      ! $1 =~ ^[1-9][0-9]{0,8}$ ]]; then
  echo "usage: $0 base-code version-name arm64.apk x86_64.apk [--previous old-arm64.apk old-x86_64.apk [--previous-universal old.apk]]" >&2
  exit 2
fi
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
tools="${ANDROID_HOME:?}/build-tools/${BUILD_TOOLS:-36.0.0}"

fail() {
  echo "$1" >&2
  exit 1
}

version_code() {
  local abi=$1 apk=$2 info
  local package="^package: name='app[.]velum' versionCode='([1-9][0-9]{0,9})' versionName='([^']*)'([[:space:]]|$)"
  info=$("$tools/aapt" dump badging "$apk") || fail "$apk: cannot read package metadata"
  [[ ${info%%$'\n'*} =~ $package ]] || fail "$apk: expected app.velum with a numeric versionCode"
  local code=${BASH_REMATCH[1]} version=${BASH_REMATCH[2]}
  [[ $# == 2 || $version == "$3" ]] || fail "$apk: unexpected versionName"
  local native
  native=$(grep '^native-code:' <<<"$info") || fail "$apk: missing ABI list"
  if [[ $abi == universal ]]; then
    [[ $native == "native-code: 'arm64-v8a' 'x86_64'" ||
       $native == "native-code: 'x86_64' 'arm64-v8a'" ]] || fail "$apk: expected both supported ABIs"
  else
    [[ $native == "native-code: '$abi'" ]] || fail "$apk: expected only $abi"
  fi
  if grep -q '^application-debuggable' <<<"$info"; then fail "$apk: debuggable package"; fi
  printf '%s\n' "$code"
}

# Pin all supplied APKs to one verified signing certificate, including across ABIs.
certificate=''
check_signer() {
  local apk=$1 report digests
  local pattern='^Signer #1 certificate SHA-256 digest: ([[:xdigit:]]{64})$'
  report=$("$tools/apksigner" verify --print-certs "$apk") || fail "$apk: signature verification failed"
  digests=$(grep -E '^Signer #[0-9]+ certificate SHA-256 digest:' <<<"$report") || fail "$apk: missing certificate digest"
  [[ $digests =~ $pattern ]] || fail "$apk: expected exactly one SHA-256 signing certificate digest"
  local digest=${BASH_REMATCH[1],,}
  [[ -z $certificate || $certificate == "$digest" ]] || fail "$apk: signing certificate mismatch"
  certificate=$digest
}

# Previous APKs must also be release artifacts, even if signed by the same key.
check_release() {
  local abi=$1 apk=$2
  local -a options=()
  if [[ $abi != universal ]]; then options=(--abi "$abi"); fi
  python3 -I "$root/scripts/check-android-apk.py" --release "${options[@]}" --dexdump "$tools/dexdump" "$apk"
}

check() {
  local abi=$1 apk=$2 expected=$3 version=$4 previous=$5 code old
  check_release "$abi" "$apk"
  code=$(version_code "$abi" "$apk" "$version")
  [[ $code == "$expected" ]] || fail "$apk: expected versionCode=$expected"
  if [[ -n $previous ]]; then
    old=$(version_code "$abi" "$previous")
    # For the same ABI the Flutter offset cancels (docs/releasing.md).
    (( code >= old + 5000 )) || fail "$apk: versionCode=$code must exceed $old by at least 5000 for $abi"
    check_release "$abi" "$previous"
    check_signer "$previous"
    check_signer "$apk"
  fi
  printf '%s versionCode=%d\n' "$abi" "$code"
}
check arm64-v8a "$3" "$(($1+2000))" "$2" "${6:-}"
check x86_64 "$4" "$(($1+4000))" "$2" "${7:-}"
# One --split-per-abi build shares its DEX files. Matching version codes
# and certificates alone can also describe two different candidate builds.
python3 -I - "$3" "$4" <<'PYTHON'
import re
import sys
import zipfile


def dex_names(apk):
    return {name for name in apk.namelist() if re.fullmatch(r'classes[0-9]*\.dex', name)}


with zipfile.ZipFile(sys.argv[1]) as arm, zipfile.ZipFile(sys.argv[2]) as x64:
    names = dex_names(arm)
    if names != dex_names(x64):
        sys.exit('Current splits have different DEX file lists')
    for name in sorted(names):
        with arm.open(name) as a, x64.open(name) as b:
            while True:
                chunk = a.read(1024 * 1024)
                if chunk != b.read(1024 * 1024):
                    sys.exit(f'Current splits differ in {name}')
                if not chunk:
                    break
PYTHON
if [[ $# == 9 ]]; then
  old=$(version_code universal "$9")
  # The universal versionCode has no ABI offset.
  (( $1 >= old + 5000 )) || fail "$9: base code must exceed $old by at least 5000"
  check_release universal "$9"
  check_signer "$9"
  echo "Verified previous universal APK"
fi
if [[ $# -ge 7 ]]; then
  echo "Verified matching signing certificates and increasing version codes for both ABIs"
fi
