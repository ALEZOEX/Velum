#!/usr/bin/env python3
"""Check opt-in full Xray preview and refresh in a disposable VelumLab.

Run python3 -IB scripts/test-android-full-xray.py --disposable --apk lab.apk
in the fresh isolated AOSP lab with the debug-only entry point described in
test-android-subscription-https.py. Discard both the lab build and AVD afterwards.
"""
import argparse
import json
from pathlib import Path
import runpy
import subprocess
import zipfile


REVIEW = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-review.py')))
HTTPS, X, LAB, UPGRADE = (REVIEW[key] for key in ('HTTPS', 'X', 'LAB', 'UPGRADE'))
require, shell, tap, ui = HTTPS['require'], HTTPS['shell'], HTTPS['tap'], HTTPS['ui']
control, consumed = X['control'], REVIEW['consumed']
COUNT = 187
SUMMARY = (
    'Ранее — 4 · Получено — 187',
    'К импорту — 187 · Дубликаты — 0',
    'С SNI — 187',
    'TCP — 94 · XHTTP — 93',
    'Формат — JSON Xray',
)


def responses():
    rows = json.loads(X['fixture']())[:COUNT]
    initial = json.dumps(rows[:4]).encode()
    candidates = []
    for i, row in enumerate(rows, 1):
        proxy, = row['outbounds']
        tag = 'own' if i <= 4 else 'partner'
        candidates.append(dict(proxy, tag=f'{tag}-{i:03}'))
        row['outbounds'].extend([{'tag': 'direct', 'protocol': 'freedom'},
                                 {'tag': 'block', 'protocol': 'blackhole'}])
        row['dns'] = {'servers': ['192.0.2.53', '192.0.2.54']}
        row['routing'] = {'domainStrategy': 'IPIfNonMatch', 'rules': [
            {'type': 'field', 'outboundTag': 'block',
             'domain': [f'domain:blocked{j}.invalid' for j in range(92)]},
            {'type': 'field', 'outboundTag': 'direct', 'ip': ['192.0.2.0/24']},
            {'type': 'field', 'outboundTag': 'proxy', 'network': 'tcp,udp'},
        ]}
    auto = {
        'remarks': 'Авто', 'outbounds': candidates, 'dns': rows[0]['dns'],
        'routing': {
            'balancers': [{'tag': 'best', 'selector': ['own-', 'partner-'],
                           'strategy': {'type': 'leastPing'}}],
            'rules': [{'type': 'field', 'balancerTag': 'best', 'network': 'tcp,udp'}],
        },
        'observatory': {'subjectSelector': ['own-', 'partner-'],
                        'probeURL': 'https://probe.invalid/', 'probeInterval': '1m'},
    }
    full = json.dumps([auto, *rows], ensure_ascii=False, indent=2).encode()
    require(len(full) > 1024 * 1024, 'Expected a full response over 1 MiB')
    return (200, initial, None), (200, full, None)


class Provider(HTTPS['Fixture']):
    def do_GET(self):
        # Check the raw request target before delegating Host, agent and body
        # handling. Even repeated format keys or empty extra parameters fail.
        if self.path != self.server.expected_path:
            self.server.unexpected = True
            self.send_error(400)
            return
        self.path = '/velum'
        super().do_GET()


def snapshot(selected, count):
    rows, sub = HTTPS['snapshot'](selected, count)
    require(sub.get('fullXray', False) is (count == COUNT), 'Unexpected saved full Xray setting')
    return rows, sub


def wait_refreshed(rows, before):
    # UIAutomator can omit a visible SnackBar. Its exact text and lifetime
    # are covered by mobile_subscription_feedback_test.dart. On Android,
    # require the whole card AND proof that the identical list was re-saved.
    expected = {HTTPS['TITLE'], f'Серверы · {COUNT}', 'Обновить',
                'Полный список Xray · только серверы', 'Формат ответа · JSON Xray',
                f'Распознано записей в ответе провайдера · {COUNT}',
                f'Импортировано {COUNT}. Пропущено дублей 0.'}
    for nodes in X['app_screens'](timeout=60):
        labels = [line for node in nodes for line in X['label_lines'](node)]
        if not expected.issubset(labels) or not any(s.startswith('Обновлено ') for s in labels):
            continue
        require(labels.count(HTTPS['TITLE']) == 1
                and sum(s.startswith('Серверы · ') for s in labels) == 1,
                'Ambiguous full subscription card')
        require('Последний успешный импорт' not in labels
                and not any(s.startswith(('Обновление не', 'Подписка обновлена.')) and
                            s != 'Подписка обновлена. JSON Xray' for s in labels),
                'Unexpected refresh status')
        refreshed, updated = snapshot(185, COUNT)
        if updated['lastUpdated'] == before['lastUpdated']:
            continue
        require(refreshed == rows and updated == dict(before, lastUpdated=updated['lastUpdated']),
                'Refresh changed the profiles or the provider')
        return refreshed, updated
    raise LAB['Failure']('No fresh full Xray card and committed refresh timestamp')


def exercise(server, full):
    server.expected_path = '/velum'
    server.RequestHandlerClass = Provider
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['import_url']()
    before = snapshot(0, 4)
    consumed(server)
    tap(ui('Подписки', HTTPS['FIRST'], 'Подключить VPN', unique=True))
    HTTPS['wait_subscription'](4)
    tap(control('Проверить ответ подписки'))
    toggle = control('Полный список Xray')
    x, y = LAB['control_center'](toggle)
    tap(toggle)
    # The expanded hint can push Check below the fold on a compact AVD.
    shell(f'input swipe {x} {y} {x} {y // 2} 400')
    check = control('Проверить')
    consumed(server)
    server.expected_path = '/velum?format=xray'
    server.steps.append(full)
    tap(check)
    x, y = LAB['control_center'](control(*SUMMARY))
    shell(f'input swipe {x} {y} {x} {y // 3} 400')
    save = control('Сохранить')
    consumed(server)
    require(snapshot(0, 4) == before, 'Preview modified saved subscription')
    tap(save)
    HTTPS['wait_subscription'](COUNT)
    consumed(server)
    HTTPS['home'](HTTPS['FIRST'])
    saved = snapshot(0, COUNT)
    rows, sub = saved
    require(rows[:4] == before[0] and sub['id'] == before[1]['id']
            and sub['lastUpdated'] != before[1]['lastUpdated'], 'Approval lost original subscription')

    # The last XHTTP profile is immediately before the final TCP profile.
    tap(ui(HTTPS['FIRST'], 'Подключить VPN', unique=True))
    ui('Выбор сервера')
    tap(control())
    require(control().get('focused') == 'true', 'Server search has no focus')
    shell('input text front186.invalid && input keyevent ENTER')
    ui('Профилей 1 из 187')
    tap(control('South186', 'SNI · front186.invalid', 'VLESS · XHTTP · TLS'))
    ui('South186', 'Подключить VPN', unique=True)
    require(snapshot(185, COUNT) == saved, 'SNI selection changed subscription')
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch']('South186')
    require(snapshot(185, COUNT) == saved, 'Restart changed subscription')
    consumed(server)
    server.steps.append(full)
    HTTPS['refresh']('South186', COUNT)
    verified = wait_refreshed(rows, sub)
    consumed(server)
    HTTPS['home']('South186')
    require(snapshot(185, COUNT) == verified, 'Refresh changed on returning home')
    UPGRADE['guard'](installed=True)


def run(args):
    HTTPS['install_lab'](args)
    first, full = responses()
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[first]) as server:
        exercise(server, full)
    print('PASS 4 to 187 profiles, SNI selection and format=xray refresh after restart', flush=True)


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
