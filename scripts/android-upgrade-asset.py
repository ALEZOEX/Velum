#!/usr/bin/env python3
"""Stage two release APKs for a manual hosted test. No key or write permission."""
import hashlib
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys


HERE = Path(__file__).parent
REGISTRY = runpy.run_path(str(HERE / 'android-preview-version.py'))
VERSIONS = REGISTRY['CANDIDATES']
REPO = 'ALEZOEX/Velum'


def fetch(directory, reference, token):
    match = re.fullmatch(r'([1-9][0-9]{0,2}):([1-9][0-9]{0,17}):([a-f0-9]{64})', reference)
    if not match or int(match[1]) not in VERSIONS or int(match[1]) < 8:
        raise ValueError('Expected registered build number (8+), numeric asset ID and lowercase SHA-256')
    number, asset, expected = int(match[1]), match[2], match[3]
    directory.mkdir(mode=0o700)
    # Accept only assets from this repository. Do not accept URLs or paths as inputs.
    # The runner has contents:read; if a draft is inaccessible, fail before ADB.
    with (directory / 'candidate.apk').open('xb') as out:
        subprocess.run(['gh', 'api', '--hostname', 'github.com', '-H', 'Accept: application/octet-stream',
                        f'repos/{REPO}/releases/assets/{asset}'], stdout=out, check=True, timeout=180,
                       env={'PATH': os.environ['PATH'], 'HOME': os.environ['HOME'], 'GH_TOKEN': token})
    with (directory / 'candidate.apk').open('rb') as current:
        if hashlib.file_digest(current, 'sha256').hexdigest() != expected:
            raise ValueError('Candidate asset SHA-256 differs from the offline signing result')
    previous = VERSIONS[number - 1][0]
    filename = f'velum-android-x86_64-{previous.removeprefix("0.1.0-")}.apk'
    tag = 'v' if number - 1 in REGISTRY['BETA_SLOTS'] else 'android-v'
    url = f'https://github.com/{REPO}/releases/download/{tag}{previous}/{filename}'
    with (directory / 'previous.apk').open('xb') as out:
        subprocess.run(['curl', '-q', '--fail', '--location', '--silent', '--show-error',
                        '--proto', '=https', '--max-filesize', '200000000', url],
                       stdout=out, check=True, timeout=180, env={'PATH': os.environ['PATH']})
    # The offline installer checks both APKs again for the exact release, ABI,
    # versionCode, lack of lab assets and the pinned public signing certificate.
    (directory / 'preview').write_text(str(number), encoding='ascii')
    print(f'Verified download SHA-256 {expected} for upgrade to {VERSIONS[number][0]}')


if __name__ == '__main__':
    try:
        if (os.getenv('GITHUB_REPOSITORY') != REPO or os.getenv('GITHUB_EVENT_NAME') != 'workflow_dispatch'
                or os.getenv('RUNNER_ENVIRONMENT') != 'github-hosted'):
            sys.exit('Requires a manual Velum dispatch on a hosted runner')
        fetch(Path(os.environ['RUNNER_TEMP']) / 'upgrade', os.environ['UPGRADE'], os.environ.pop('GH_TOKEN'))
    except (KeyError, OSError, subprocess.SubprocessError, ValueError) as error:
        sys.exit(f'Cannot stage signed upgrade ({type(error).__name__}). Check asset visibility, ID and SHA-256.')
