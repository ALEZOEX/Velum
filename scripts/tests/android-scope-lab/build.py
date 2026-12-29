#!/usr/bin/env python3
"""Build a test-only Android launcher APK with a fresh disposable signing key."""
import argparse
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import zipfile

HERE = Path(__file__).resolve().parent


def build(output, *, shell_probe=False):
    sdk = Path(os.environ.get('ANDROID_HOME') or os.environ['ANDROID_SDK_ROOT']).resolve()
    tools = sdk / 'build-tools/36.0.0'
    android = sdk / 'platforms/android-36/android.jar'
    java = Path(os.environ['JAVA_HOME']).resolve()
    with tempfile.TemporaryDirectory(prefix='scope-build-', dir=output.parent) as tmp:
        folder = Path(tmp)
        env = {'JAVA_HOME': str(java), 'PATH': f'{java}/bin:{os.defpath}', 'LC_ALL': 'C',
               'HOME': tmp, 'TMPDIR': tmp, 'ANDROID_USER_HOME': tmp}

        def run(*args, password=None):
            options = env if password is None else dict(env, VELUM_LAB_PASSWORD=password)
            subprocess.run(args, cwd=folder, env=options, check=True, timeout=60, stdin=subprocess.DEVNULL)

        run('javac', '--release', '17', '-classpath', android, '-d', 'classes',
            HERE / ('ShellProbe.java' if shell_probe else 'ProbeActivity.java'), HERE / 'FixtureHttp.java')
        run('javac', '--release', '17', '-classpath', 'classes', '-d', 'tests', HERE / 'FixtureHttpTest.java')
        run('java', '-classpath', 'classes:tests', 'app.velum.scopelab.FixtureHttpTest')
        run(tools / 'd8', '--lib', android, '--min-api', '26', '--output', '.',
            *sorted((folder / 'classes').rglob('*.class')))
        if shell_probe:
            # Only these two repository sources may run as the emulator
            # shell. Do not load code from either caller-supplied APK.
            os.link(folder / 'classes.dex', output)
            return
        run(tools / 'aapt2', 'link', '-I', android, '--manifest', HERE / 'AndroidManifest.xml',
            '-o', 'unsigned.apk')
        with zipfile.ZipFile(folder / 'unsigned.apk', 'a', zipfile.ZIP_DEFLATED) as apk:
            apk.write(folder / 'classes.dex', 'classes.dex')
        run(tools / 'zipalign', '4', 'unsigned.apk', 'aligned.apk')
        password = secrets.token_hex(24)
        run('keytool', '-genkeypair', '-keystore', 'temporary.p12', '-storetype', 'PKCS12',
            '-alias', 'scope-lab', '-storepass:env', 'VELUM_LAB_PASSWORD', '-keyalg', 'RSA',
            '-keysize', '2048', '-validity', '1', '-dname', 'CN=Velum Scope Lab', password=password)
        run(tools / 'apksigner', 'sign', '--ks', 'temporary.p12', '--ks-pass', 'env:VELUM_LAB_PASSWORD',
            '--v4-signing-enabled', 'false', '--out', 'lab.apk', 'aligned.apk', password=password)
        run(tools / 'apksigner', 'verify', '--verbose', 'lab.apk')
        run(tools / 'zipalign', '-c', '4', 'lab.apk')
        # Publish only a verified APK. A pre-existing path must never be replaced.
        os.link(folder / 'lab.apk', output)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='new APK path in an existing directory')
    args = parser.parse_args()
    output = args.output.absolute()
    if output.suffix != '.apk' or not output.parent.is_dir() or os.path.lexists(output):
        parser.error('specify a new .apk path in an existing directory')
    os.umask(0o077)
    build(output)
    print(f'PASS local response checks, alignment and signing: {output}')
