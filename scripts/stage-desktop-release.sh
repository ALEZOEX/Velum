#!/usr/bin/env bash
# Stage only the exact main archives exercised on the release commit.
# Consume report data as JSON. Never run or source anything from an artifact.
set -euo pipefail

src=${1:?expected a directory with the six Build artifacts}
out=${2:?expected an unused output path}
sha=${3:?expected the tagged commit}
[[ "$sha" =~ ^[0-9a-f]{40}$ ]]
linux=velum-linux-x64.tar.gz
windows=velum-windows-x64.zip

digest() {
  local archive=$1 filename=$2 computed expected
  computed=$(sha256sum < "$archive" | cut -d' ' -f1)
  expected=$(tr -d '\r' < "$archive.sha256")
  if [[ "$expected" != "$computed  $filename" ]]; then
    echo "Missing or mismatched checksum for $filename" >&2
    return 1
  fi
  printf '%s' "$computed"
}

linux_sha=$(digest "$src/desktop-linux/$linux" "$linux")
windows_sha=$(digest "$src/desktop-windows/$windows" "$windows")
for probe in proxy wintun xhttp wireguard; do
  report="$src/windows-zip-$probe/velum-runtime-$probe.json"
  jq -se --arg probe "$probe" --arg sha "$sha" --arg hash "$windows_sha" '
    length == 1 and (.[0] | .passed == true and .case == $probe and
      .commit == $sha and .archive_sha256 == $hash and
      (.checks | type == "array" and length > 0) and
      ($probe != "wireguard" or (
        (.sha256 | keys == ["sing-box.exe", "velumd.exe"] and
          all(.[]; type == "string" and test("^[0-9a-f]{64}$"))) and
        (.sessions | type == "array" and map(.shutdown) == ["disconnect", "kill"] and
          all(.[]; .traffic == ["http4", "udp4", "http6", "udp6"] and .child_stopped == true and
            (.outer_sent | type == "number" and . >= 4) and
            (.outer_received | type == "number" and . >= 4))))))
  ' "$report" >/dev/null || {
    echo "Invalid Windows runtime report for $probe" >&2
    exit 1
  }
done

mkdir "$out"
cp "$src/desktop-linux/$linux" "$src/desktop-windows/$windows" "$out/"
(
  cd "$out"
  printf '%s  %s\n' "$linux_sha" "$linux" "$windows_sha" "$windows" > SHA256SUMS
  sha256sum -c SHA256SUMS
)
