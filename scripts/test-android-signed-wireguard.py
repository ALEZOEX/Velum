"""Exercise WireGuard on a trusted signed x86_64 APK in an empty AOSP 34 VelumLab.

Run python3 -IB scripts/test-android-signed-wireguard.py --disposable-local
--previous alpha5.apk --apk candidate.apk --preview 8 --ndk "$NDK" --core "$CORE"
inside the private local WireGuard lab from docs/android-vpn-test.md. Leave
port 19080 free for the built-in SOCKS peer. For --outage prepare both Wi-Fi
and mobile data beforehand. Add --require-first-http4 to reject a lost
first request even during a change of uplink. Discard the AVD on every exit. The test enables
Always-on and Lockdown and force-stops Velum after switching back to SOCKS.
Checks apply to the observed probes, not continuous leak prevention.

On the hosted dispatch AVD after prepare_hosted_handoff(), replace
--disposable-local with --disposable --official --hosted and supply adjacent
published previews (--previous N-1, --apk N, --preview N).
"""
import argparse
import os
import runpy
import tempfile
import threading
from contextlib import contextmanager
from pathlib import Path

HERE = Path(__file__).resolve().parent
REC = runpy.run_path(str(HERE / 'test-android-signed-recovery.py'))
WG = runpy.run_path(str(HERE / 'test-android-wireguard.py'))
LAB, PREP, SIGNED = REC['LAB'], REC['PREP'], REC['SIGNED']
LOCK, peer = REC['LOCK'], REC['peer']
require, shell = LAB['require'], LAB['shell']


@contextmanager
def socks():
    require(peer.isolated(), 'Expected private loopback')
    with peer.Server(peer.SOCKS, peer.Peer) as server:
        server.nonce = LAB['NONCE']
        thread = threading.Thread(target=server.serve_forever, args=(.1,))
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join()


def stop(pid, check):
    check()
    require(REC['process']() == pid, 'Velum changed before force-stop')
    shell(LOCK['STOP_COMMANDS']['force-stop'])
    stopped = LOCK['stopped']
    LOCK['wait_until'](lambda: stopped('force-stop', pid), 15, 'Process or TUN still present')
    check()
    WG['witness']('lockdown-udp')
    stopped('force-stop')
    LOCK['require_denied'](LOCK['direct_tcp']())
    stopped('force-stop')
    check()
    print('PASS Lockdown denied direct TCP and UDP without a TUN', flush=True)


def exercise(server, folder, uid, check, *, outage, require_first_http4):
    check()
    REC['traffic'](server, uid)
    # The shared SAF import checks the original tunnel using the standard
    # lab HTTP body. The checks around it use fresh challenges per family.
    server.nonce = LAB['NONCE']
    WG['import_from_downloads']()
    check()
    pid = REC['owner'](uid)
    identity, before = REC['ROUTES']['connection']()
    last = WG['transmit'](folder, require_dns=True)
    current, after = REC['ROUTES']['connection']()
    require(REC['owner'](uid) == pid and current == identity
            and all(a > b for a, b in zip(after, before, strict=True)),
            'WireGuard service or VPN changed, or TUN traffic was not bidirectional')
    if outage:
        WG['outage'](folder, require_first_http4=require_first_http4)
        check()
        require(REC['owner'](uid) == pid and REC['ROUTES']['connection']()[0] == identity,
                'WireGuard service or VPN changed during outage')
    LAB['active'](WG['NAME'])
    snapshot = WG['counters'](folder)
    WG['changes'](last, snapshot)
    WG['select_profile']('VelumLab')
    check()
    session = REC['traffic'](server, uid)
    # The local SOCKS fixture refuses both private WG destinations. Probe
    # them with the peer still live to catch a stale route or delayed reply.
    WG['witness']('outage')
    require(REC['traffic'](server, uid) == session, 'SOCKS session changed during negative probes')

    def quiet():
        require(not any(WG['changes'](snapshot, WG['counters'](folder)).values()),
                'WireGuard peer saw traffic after switching to SOCKS')

    quiet()
    stop(session[0], check)
    quiet()  # Include late arrivals during the direct TCP/UDP controls.
    print('PASS fresh SOCKS IPv4+IPv6 HTTP, no WireGuard TCP/UDP replies or peer traffic', flush=True)


def run(args):
    if args.hosted:
        require(args.disposable and args.official and not args.disposable_local,
                '--hosted requires --disposable and --official')
        require(args.preview >= 2, 'Hosted WireGuard requires adjacent previews')
    else:
        require(args.disposable_local and not args.disposable and not args.official,
                'Requires --disposable-local or --disposable --official --hosted')
    require(not args.require_first_http4 or args.outage, '--require-first-http4 requires --outage')
    links = PREP['guard'](disposable_local=not args.hosted)
    require(not args.outage or {'WIFI', 'MOBILE'} <= links.keys(),
            'Prepare both emulated uplinks for --outage')
    apk, code = SIGNED['candidate'](args)
    core = args.core.resolve(strict=True)
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='velum-signed-wg.') as tmp, socks() as server:
        root = Path(tmp)
        guest = WG['build_probe'](root, args.ndk)
        REC['UPGRADE']['install'](apk, code, replace=False)
        original = REC['guest']('normal', code)
        REC['configure']('lockdown')

        def check():
            if args.hosted:
                # The installed guest no longer satisfies the empty-image guard.
                require(all(os.environ.get(key) == value for key, value in PREP['HOSTED'].items()),
                        'Requires the hosted Velum Android dispatch job')
                WG['guard']()
                LAB['emulator']()
            else:
                WG['local_guard']()
            require(REC['guest']('lockdown', code) == original, 'Guest boot ID or Velum UID changed')

        with WG['stage'](root, core, guest, check) as folder:
            exercise(server, folder, original[1], check, outage=args.outage,
                     require_first_http4=args.require_first_http4)
    print(f'PASS signed versionCode={code} SAF WireGuard, dual-stack HTTP/UDP/DNS, '
          'SOCKS return, Lockdown and fixture cleanup', flush=True)


def parser():
    cli = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    mode = cli.add_mutually_exclusive_group(required=True)
    mode.add_argument('--disposable-local', action='store_true')
    mode.add_argument('--hosted', action='store_true', help='Require the hosted dispatch guard')
    cli.add_argument('--disposable', action='store_true', help='Require --hosted and --official')
    cli.add_argument('--official', action='store_true', help='Require adjacent published previews in hosted mode')
    for option in ('--previous', '--apk', '--ndk', '--core'):
        cli.add_argument(option, type=Path, required=True)
    release = SIGNED['SIGNED']
    cli.add_argument('--preview', action=release['PreviewAction'], nargs='?', default=0,
                     choices=[str(n) for n in release['CANDIDATES'] if n >= 2],
                     help='Bare --preview selects preview.1. Omit for official alpha.6.')
    cli.add_argument('--outage', action='store_true', help='Disable and restore both guest uplinks')
    cli.add_argument('--require-first-http4', action='store_true',
                     help='Require the first HTTP4 reply after enabling Wi-Fi, even while the uplink changes')
    return cli


def main(argv=None):
    cli = parser()
    try:
        run(cli.parse_args(argv))
    except (LAB['Failure'], SIGNED['LAB']['Failure'], REC['ROUTES']['LAB']['Failure'],
            PREP['LAB']['Failure'], PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure'],
            WG['LAB']['Failure'], WG['PEER']['Failure'], WG['PEER']['LAB']['Failure']) as error:
        cli.exit(1, f'FAIL {error}\n')
    except Exception as error:  # noqa: BLE001 - prevent unexpected command errors leaking profile data
        cli.exit(1, f'FAIL {type(error).__name__}. Check lab, peer, NDK and APK inputs.\n')


if __name__ == '__main__':
    main()
