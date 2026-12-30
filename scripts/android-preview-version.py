#!/usr/bin/env python3
"""Use the same registered preview for offline signing and guest upgrades."""
import re
import sys


# Public fingerprint from both published preview.7 and preview.8 x86_64 APKs.
VELUM_SIGNER = b'e28cb6cd9c340531054bf448d7b60dc70228ff995283c3494a5d600bab9d5a8d'

# (versionName, x86_64 versionCode). The Flutter split adds 4000 for x86_64
# and 2000 for arm64-v8a. Zero is reserved for the upcoming desktop alpha.
CANDIDATES = {
    0: ('0.1.0-alpha.6', 24000),
    1: ('0.1.0-alpha.6-preview.1', 19000),
    2: ('0.1.0-alpha.6-preview.2', 19001),
    3: ('0.1.0-alpha.6-preview.3', 19002),
    4: ('0.1.0-alpha.6-preview.4', 19003),
    5: ('0.1.0-alpha.6-preview.5', 19004),
    6: ('0.1.0-alpha.6-preview.6', 19005),
    7: ('0.1.0-alpha.6-preview.7', 19006),
    8: ('0.1.0-alpha.6-preview.8', 19007),
    9: ('0.1.0-alpha.6-preview.9', 19008),
    10: ('0.1.0-alpha.6-preview.10', 19009),
    11: ('0.1.0-alpha.6-preview.11', 19010),
    # 19011 and 19012 were used by private upgrade and routing candidates.
    12: ('0.1.0-alpha.6-preview.12', 19013),
}


def latest(version, candidates=CANDIDATES):
    if len(candidates) < 2 or sorted(candidates) != list(range(len(candidates))):
        raise ValueError('Missing preview or non-sequential registration')
    name, ceiling = candidates[0]
    if (not re.fullmatch(r'\d+\.\d+\.\d+-alpha\.[1-9]\d*', name)
            or version != f'{name}+{ceiling - 4000}'):
        raise ValueError('Preview registration does not match pubspec')
    previous = 4000
    for number in range(1, len(candidates)):
        current, code = candidates[number]
        if current != f'{name}-preview.{number}' or not previous < code < ceiling:
            raise ValueError('Invalid preview name or versionCode order')
        previous = code
    return f'{current}+{code - 4000}'


if __name__ == '__main__':
    if len(sys.argv) != 2:
        sys.exit('Expected the version from pubspec.yaml')
    try:
        print(latest(sys.argv[1]))
    except ValueError as exc:
        sys.exit(str(exc))
