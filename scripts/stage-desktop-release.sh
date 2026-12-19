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
if ! command -v python3 >/dev/null; then
  echo 'Python 3 is required to verify the Windows ZIP' >&2
  exit 1
fi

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
python3 -I - "$src" "$windows" "$windows_sha" "$sha" <<'PY'
import hashlib
import json
from pathlib import Path, PureWindowsPath
import stat
import sys
import zipfile

root, filename, archive_hash, commit = sys.argv[1:]
root = Path(root)
archive = root / 'desktop-windows' / filename
MAX_ZIP = 512 * 1024 * 1024
MAX_ENGINE = 128 * 1024 * 1024
MAX_REPORT = 64 * 1024


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def unique_fields(pairs):
    data = dict(pairs)
    require(len(data) == len(pairs), 'Duplicate Windows report field')
    return data


def engine_hashes():
    require(archive.stat().st_size <= MAX_ZIP, 'Windows ZIP exceeds size limit')
    hashes = {}
    with zipfile.ZipFile(archive) as package:
        # Reject ambiguous Windows paths before selecting the canonical entries.
        seen = set()
        for member in package.infolist():
            path = PureWindowsPath(member.filename)
            require(member.orig_filename == member.filename and not path.anchor and '..' not in path.parts
                    and all(not part.endswith((' ', '.')) and ':' not in part for part in path.parts)
                    and path not in seen, 'Unsafe or duplicate Windows ZIP path')
            seen.add(path)
        for name in ('velumd.exe', 'sing-box.exe', 'xray.exe'):
            path = 'bin/' + name
            require(path in package.namelist(), 'Missing Windows executable ' + name)
            member = package.getinfo(path)
            require(stat.S_IFMT(member.external_attr >> 16) in (0, stat.S_IFREG)
                    and member.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                    and 0 < member.file_size <= MAX_ENGINE, 'Invalid Windows executable or size limit exceeded')
            digest = hashlib.sha256()
            size = 0
            with package.open(member) as stream:
                for block in iter(lambda: stream.read(1024 * 1024), b''):
                    size += len(block)
                    require(size <= MAX_ENGINE, 'Windows executable exceeds size limit')
                    digest.update(block)
            require(size == member.file_size, 'Truncated Windows executable')
            hashes[name] = digest.hexdigest()
    return hashes


def wireguard_session(data, shutdown):
    return (isinstance(data, dict) and data.get('shutdown') == shutdown
            and data.get('traffic') == ['http4', 'udp4', 'http6', 'udp6']
            and data.get('child_stopped') is True
            and all(type(data.get(k)) is int and data[k] >= 4 for k in ('outer_sent', 'outer_received')))


engines = engine_hashes()
for probe in ('proxy', 'wintun', 'xhttp', 'wireguard'):
    report = root / f'windows-zip-{probe}' / f'velum-runtime-{probe}.json'
    error = f'Invalid Windows runtime report for {probe}'
    with report.open('rb') as stream:
        raw = stream.read(MAX_REPORT + 1)
    require(len(raw) <= MAX_REPORT, error)
    data = json.loads(raw.decode('utf-8'), object_pairs_hook=unique_fields)
    expected = {name: value for name, value in engines.items() if probe == 'xhttp' or name != 'xray.exe'}
    require(isinstance(data, dict) and data.get('passed') is True and data.get('case') == probe
            and data.get('commit') == commit and data.get('archive_sha256') == archive_hash
            and data.get('sha256') == expected and isinstance(data.get('checks'), list) and data['checks'], error)
    if probe == 'wireguard':
        sessions = data.get('sessions')
        require(isinstance(sessions, list) and len(sessions) == 2
                and wireguard_session(sessions[0], 'disconnect') and wireguard_session(sessions[1], 'kill'), error)
PY

mkdir "$out"
cp "$src/desktop-linux/$linux" "$src/desktop-windows/$windows" "$out/"
(
  cd "$out"
  printf '%s  %s\n' "$linux_sha" "$linux" "$windows_sha" "$windows" > SHA256SUMS
  sha256sum -c SHA256SUMS
)
