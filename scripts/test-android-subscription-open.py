#!/usr/bin/env python3
"""Open a subscription's servers and select an XHTTP profile by SNI.

Run python3 -IB scripts/test-android-subscription-open.py --disposable --apk lab.apk
in a fresh isolated VelumLab with the debug-only entry point described in
test-android-subscription-https.py. Discard the lab build and AVD afterwards.
"""
import argparse
from pathlib import Path
import runpy
import subprocess
import zipfile


REVIEW = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-review.py')))
HTTPS, LAB, UPGRADE = REVIEW['HTTPS'], REVIEW['LAB'], REVIEW['UPGRADE']
require, shell, tap, ui = HTTPS['require'], HTTPS['shell'], HTTPS['tap'], HTTPS['ui']
control, snapshot = REVIEW['control'], HTTPS['snapshot']
COUNT, TARGET, SNI = HTTPS['COUNT'], HTTPS['LAST'], HTTPS['X']['SNI']
DETAILS = (TARGET, 'SNI · ' + SNI, 'VLESS · XHTTP · TLS')


def exercise(server):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['import_url']()
    REVIEW['consumed'](server)
    saved = snapshot(0, COUNT)

    tap(ui('Подписки', HTTPS['FIRST'], 'Подключить VPN', unique=True))
    # The count is a separate button. Do not tap the provider title.
    tap(ui(f'Серверы · {COUNT}', HTTPS['TITLE'], unique=True))
    control(f'Профилей {COUNT} из {COUNT}  ·  TCP-адресов 1')
    tap(control())
    require(control().get('focused') == 'true', 'Server search has no focus')
    shell(f'input text {SNI} && input keyevent ENTER')
    # This action only appears when the search is scoped to a subscription.
    control('Все серверы этой подписки')
    control(f'Профилей 1 из {COUNT}  ·  TCP-адресов 1')
    tap(control(*DETAILS))

    # Do not navigate back manually. Choosing a server must open the VPN tab.
    ui(TARGET, 'Подключить VPN', unique=True)
    control(*DETAILS)
    require(snapshot(COUNT - 1, COUNT) == saved, 'Selection changed subscription')
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](TARGET)
    control(*DETAILS)
    require(snapshot(COUNT - 1, COUNT) == saved, 'Restart changed subscription')
    UPGRADE['guard'](installed=True)
    REVIEW['consumed'](server)


def run(args):
    HTTPS['install_lab'](args)
    full = HTTPS['responses']()[1]
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[full]) as server:
        exercise(server)
    print('PASS 188 subscription servers, XHTTP selection by SNI on VPN tab and after restart',
          flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
