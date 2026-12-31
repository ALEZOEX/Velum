#!/usr/bin/env bash
# Stage only the exact main archives exercised on the release commit.
# Consume report data as JSON. Never run or source anything from an artifact.
set -euo pipefail

src=${1:?expected a directory with the desktop packages and Windows reports}
out=${2:?expected an unused output path}
sha=${3:?expected the tagged commit}
[[ "$sha" =~ ^[0-9a-f]{40}$ ]]
linux=velum-linux-x64.tar.gz
windows=velum-windows-x64.zip
if ! command -v python3 >/dev/null; then
  echo 'Python 3 is required to verify the desktop archives' >&2
  exit 1
fi

digest() {
  local archive=$1 filename=$2 computed expected
  computed=$(sha256sum < "$archive" | cut -d' ' -f1)
  # Compare raw bytes. A shell variable would silently drop embedded NULs.
  expected="$computed  $filename"
  if ! cmp -s -- "$archive.sha256" <(printf '%s\n' "$expected") &&
     ! cmp -s -- "$archive.sha256" <(printf '%s\r\n' "$expected") &&
     ! cmp -s -- "$archive.sha256" <(printf '%s' "$expected"); then
    echo "Missing or mismatched checksum for $filename" >&2
    return 1
  fi
  printf '%s' "$computed"
}

linux_sha=$(digest "$src/desktop-linux/$linux" "$linux")
windows_sha=$(digest "$src/desktop-windows/$windows" "$windows")
baseline="$(dirname -- "${BASH_SOURCE[0]}")/tests/windows-upgrade-baseline.txt"
python3 -I - "$src" "$linux" "$windows" "$windows_sha" "$sha" "$baseline" <<'PY'
import hashlib
import json
from pathlib import Path, PurePosixPath, PureWindowsPath
import re
import stat
import sys
import tarfile
import zipfile

root, linux, filename, archive_hash, commit, baseline = sys.argv[1:]
root = Path(root)
archive = root / 'desktop-windows' / filename
MAX_ARCHIVE = 512 * 1024 * 1024
MAX_ENGINE = 128 * 1024 * 1024
MAX_REPORT = 64 * 1024


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def unique_fields(pairs):
    data = dict(pairs)
    require(len(data) == len(pairs), 'Duplicate Windows report field')
    return data


def check_engine(stream, name, size):
    require(0 < size <= MAX_ENGINE, f'Invalid {name} size or size limit exceeded')
    digest = hashlib.sha256()
    total = 0
    daemon = name in ('velumd', 'velumd.exe')
    found = False
    expected = commit.encode() + b'\n'
    marker = b'\nbuild\tvcs.revision='
    tail = b''
    for block in iter(lambda: stream.read(1024 * 1024), b''):
        total += len(block)
        require(total <= size, f'{name} exceeds size limit')
        digest.update(block)
        if daemon:
            # Go may embed the same build settings twice. Check every stamp,
            # including a revision line spanning two consecutive blocks.
            window = tail + block
            for stamp in re.finditer(re.escape(marker), window):
                if stamp.end() + len(expected) > len(window) and total < size:
                    break
                require(window.startswith(expected, stamp.end()), f'Unexpected {name} revision')
                found = True
            tail = window[-(len(marker) + len(expected) - 1):]
    require(total == size, f'Truncated {name}')
    require(not daemon or found, f'Missing {name} revision')
    return digest.hexdigest()


def check_directories(paths, files):
    require(not any(parent in files for path in paths for parent in path.parents),
            'Archive file also used as directory')


def verify_linux():
    package = root / 'desktop-linux' / linux
    require(package.stat().st_size <= MAX_ARCHIVE, 'Linux archive exceeds size limit')
    required = {'bundle/velum', 'bundle/bin/velumd', 'bundle/bin/sing-box', 'bundle/bin/xray'}
    seen = set()
    files = set()
    with tarfile.open(package, 'r|gz') as bundle:
        for member in bundle:
            path = PurePosixPath(member.name)
            require(path.parts and path.parts[0] == 'bundle' and '..' not in path.parts
                    and member.name == path.as_posix() and path not in seen
                    and (member.isdir() or member.isfile()), 'Unsafe or duplicate Linux archive entry')
            seen.add(path)
            if member.isfile():
                files.add(path)
            if member.name in required:
                require(member.isfile() and member.mode == 0o755 and member.size > 0,
                        'Invalid Linux executable ' + member.name)
                required.remove(member.name)
            if member.name == 'bundle/bin/velumd':
                with bundle.extractfile(member) as stream:
                    check_engine(stream, 'velumd', member.size)
    check_directories(seen, files)
    require(not required, f'Missing Linux executables: {sorted(required)}')


def engine_hashes():
    require(archive.stat().st_size <= MAX_ARCHIVE, 'Windows ZIP exceeds size limit')
    hashes = {}
    with zipfile.ZipFile(archive) as package:
        # Reject ambiguous Windows paths before selecting the canonical entries.
        seen = set()
        files = set()
        for member in package.infolist():
            path = PureWindowsPath(member.filename)
            require(member.orig_filename == member.filename and not path.anchor and '..' not in path.parts
                    and all(not part.endswith((' ', '.')) and ':' not in part for part in path.parts)
                    and path not in seen, 'Unsafe or duplicate Windows ZIP path')
            seen.add(path)
            if not member.is_dir():
                files.add(path)
        check_directories(seen, files)
        for name in ('velumd.exe', 'sing-box.exe', 'xray.exe'):
            path = 'bin/' + name
            require(path in package.namelist(), 'Missing Windows executable ' + name)
            member = package.getinfo(path)
            require(stat.S_IFMT(member.external_attr >> 16) in (0, stat.S_IFREG)
                    and member.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED),
                    'Invalid Windows executable')
            with package.open(member) as stream:
                hashes[name] = check_engine(stream, name, member.file_size)
    return hashes


def wireguard_session(data, shutdown):
    return (isinstance(data, dict) and data.get('shutdown') == shutdown
            and data.get('traffic') == ['http4', 'udp4', 'http6', 'udp6']
            and data.get('child_stopped') is True
            and all(type(data.get(k)) is int and data[k] >= 4 for k in ('outer_sent', 'outer_received')))


verify_linux()
engines = engine_hashes()
for probe in ('proxy', 'wintun', 'xhttp', 'wireguard', 'vision', 'scm'):
    report = root / f'windows-zip-{probe}' / f'velum-runtime-{probe}.json'
    error = f'Invalid Windows runtime report for {probe}'
    with report.open('rb') as stream:
        raw = stream.read(MAX_REPORT + 1)
    require(len(raw) <= MAX_REPORT, error)
    data = json.loads(raw.decode('utf-8'), object_pairs_hook=unique_fields)
    expected = {name: value for name, value in engines.items() if probe in ('xhttp', 'scm') or name != 'xray.exe'}
    require(isinstance(data, dict) and data.get('passed') is True and data.get('case') == probe
            and data.get('commit') == commit and data.get('archive_sha256') == archive_hash
            and data.get('sha256') == expected and isinstance(data.get('checks'), list) and data['checks']
            and all(isinstance(item, str) and item.strip() for item in data['checks']), error)
    if probe == 'scm':
        previous = Path(baseline).read_text(encoding='ascii').rstrip('\n')
        previous_digest = data.get('previous_daemon_sha256')
        require(re.fullmatch('[0-9a-f]{40}', previous) and previous != commit
                and data.get('previous_commit') == previous and data.get('upgrade_verified') is True
                and isinstance(previous_digest, str) and re.fullmatch('[0-9a-f]{64}', previous_digest)
                and previous_digest != engines['velumd.exe'], error)
        expected_checks = {
            f'{phase}: {result}' for phase in ('install', 'reinstall')
            for result in ('exact ZIP images, idle API with initial token and two HTTP 401 responses',
                           'verified uninstall with retained token')
        }
        expected_checks.update({'SCM automatically restarted the ZIP service: new process, idle API '
                                'with initial token and two HTTP 401 responses',
                                'service tree absent, final routes, DNS and test adapter match baseline'})
        require(expected_checks.issubset(data['checks']), error)
    if probe == 'vision':
        expected_checks = {
            f'{flow} via SOCKS5 and VLESS Vision/REALITY, child and peer socket owners checked'
            for flow in ('http', 'udp', 'dns')
        }
        expected_checks.update({'daemon child exited, profile cleared and mixed listener closed',
                                'final routes, DNS and test adapter match baseline'})
        require(expected_checks.issubset(data['checks']), error)
    if probe == 'wireguard':
        sessions = data.get('sessions')
        require(isinstance(sessions, list) and len(sessions) == 2
                and wireguard_session(sessions[0], 'disconnect') and wireguard_session(sessions[1], 'kill'), error)
PY

# Use the same directory for mkdir, cp and cd even when CDPATH is set.
[[ "$out" = /* ]] || out="$PWD/$out"
mkdir "$out"
cp -- "$src/desktop-linux/$linux" "$src/desktop-windows/$windows" "$out/"
(
  cd -P "$out"
  printf '%s  %s\n' "$linux_sha" "$linux" "$windows_sha" "$windows" > SHA256SUMS
  sha256sum -c SHA256SUMS
)
