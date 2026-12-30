#!/usr/bin/env python3
"""Use the same registered Android build for offline signing and guest upgrades."""
import argparse
import re
import sys


# Public fingerprint from both published preview.7 and preview.8 x86_64 APKs.
VELUM_SIGNER = b'e28cb6cd9c340531054bf448d7b60dc70228ff995283c3494a5d600bab9d5a8d'

# (versionName, x86_64 versionCode). The Flutter split adds 4000 for x86_64
# and 2000 for arm64-v8a. Zero is reserved for the upcoming desktop alpha.
# The legacy --preview argument identifies a lab slot. Slot 13 is a full
# beta with a regular v tag, never an alpha.6-preview.13.
BETA_SLOT = 13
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
    BETA_SLOT: ('0.1.0-beta.1', 29000),
}


def latest(version, candidates=CANDIDATES, *, beta=False):
    candidates = candidates.copy()
    registered_beta = candidates.pop(BETA_SLOT, None)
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
    if beta:
        if (len(candidates) != BETA_SLOT or registered_beta != ('0.1.0-beta.1', 29000)
                or name != '0.1.0-alpha.6' or registered_beta[1] < ceiling + 5000):
            raise ValueError('Invalid Android beta registration')
        current, code = registered_beta
    return f'{current}+{code - 4000}'


if __name__ == '__main__':
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument('version', help='version from pubspec.yaml')
    parser.add_argument('--beta', action='store_true', help='Build beta.1 instead of the latest preview')
    args = parser.parse_args()
    try:
        print(latest(args.version, beta=args.beta))
    except ValueError as exc:
        sys.exit(str(exc))
