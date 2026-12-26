"""Run AppScope against synthetic PackageManager snapshots on the JVM, without Android."""
from contextlib import redirect_stdout
import importlib.util
from io import BytesIO, StringIO
import os
from pathlib import Path
import struct
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


SOURCE = Path(__file__).resolve().parents[2] / 'app/android/app/src/main/kotlin/app/velum/AppScope.kt'
STUBS = {
    'Context': '''
package android.content
class Context(val noBackupFilesDir: java.io.File) {
    val packageName = "app.velum"
    val packageManager = android.content.pm.PackageManager()
}
class Intent(action: String) {
    companion object { const val ACTION_MAIN = "main"; const val CATEGORY_LAUNCHER = "launcher" }
    fun addCategory(category: String) = this
}
''',
    'Packages': '''
package android.content.pm
data class ApplicationInfo(val uid: Int, val label: String, val packageName: String = "test.app",
                           val enabled: Boolean = true)
data class PackageInfo(val applicationInfo: ApplicationInfo, val signatures: List<String>,
                       val sharedUserId: String? = null)
class ActivityInfo(val applicationInfo: ApplicationInfo)
class ResolveInfo(val activityInfo: ActivityInfo)
class PackageManager {
    companion object { const val GET_SIGNATURES = 64 }
    var launcher = ApplicationInfo(10123, "Original")
    var installed = PackageInfo(launcher, listOf("A", "B"))
    var owners: Array<String>? = arrayOf(launcher.packageName)
    fun queryIntentActivities(intent: android.content.Intent, flags: Int) =
        listOf(ResolveInfo(ActivityInfo(launcher)))
    fun getPackageInfo(name: String, flags: Int) = installed
    fun getApplicationLabel(app: ApplicationInfo) = app.label
    fun getPackagesForUid(uid: Int) = owners
}
''',
    'Process': '''
package android.os
object UserHandle { fun getUserHandleForUid(uid: Int) = uid / 100000 }
object Process {
    const val FIRST_APPLICATION_UID = 10000
    fun myUid() = 10124
    fun myUserHandle() = 0
    fun isApplicationUid(uid: Int) = uid % 100000 in FIRST_APPLICATION_UID..19999
}
''',
    'Util': '''
package android.util
object Base64 {
    const val NO_WRAP = 2
    fun encodeToString(data: ByteArray, flags: Int) = java.util.Base64.getEncoder().encodeToString(data)
}
class AtomicFile(val baseFile: java.io.File) {
    fun readFully(): ByteArray = error("No saved policy")
    fun startWrite(): java.io.OutputStream = error("Unexpected policy write")
    fun finishWrite(stream: java.io.OutputStream) {}
    fun failWrite(stream: java.io.OutputStream) {}
}
''',
    'Json': '''
package org.json
class JSONObject(value: Any? = null) {
    fun getJSONObject(key: String) = this
    fun keys() = emptyList<String>().iterator()
    fun getString(key: String): String = error("No saved policy")
    fun put(key: String, value: Any) = this
}
''',
    'Vpn': '''
package android.net
class VpnService {
    class Builder {
        val allowed = mutableListOf<String>()
        val excluded = mutableListOf<String>()
        fun addAllowedApplication(name: String) = allowed.add(name)
        fun addDisallowedApplication(name: String) = excluded.add(name)
    }
}
''',
    'ScopeTest': '''
package app.velum
import android.content.Context
import android.net.VpnService

fun main(args: Array<String>) {
    val context = Context(java.io.File(args.single()))
    val scope = AppScope(context)
    val pm = context.packageManager
    fun rows() = scope.inventory()["apps"] as List<*>
    fun app() = rows().single() as Map<*, *>
    val original = pm.installed
    val name = pm.launcher.packageName
    val ids = mapOf(name to (app()["id"] as String))
    val policy = AppScope.Policy("except", ids)
    scope.validate(policy)
    val except = VpnService.Builder().also(policy::applyTo)
    check(except.excluded == listOf(name) && except.allowed.isEmpty())
    val only = VpnService.Builder().also(policy.copy(mode = "only")::applyTo)
    check(only.allowed == listOf(name) && only.excluded.isEmpty())
    val all = VpnService.Builder().also(AppScope.Policy("all", emptyMap())::applyTo)
    check(all.allowed.isEmpty() && all.excluded.isEmpty())

    // The launcher query preceded a replacement. Never pair its old label with a new signer.
    val replacement = pm.launcher.copy(label = "Replacement")
    pm.installed = original.copy(applicationInfo = replacement, signatures = listOf("C"))
    check(app()["label"] == "Replacement") { "Stale launcher label paired with the new signer" }
    check(app()["id"] != ids[name])
    check(runCatching { scope.validate(policy) }.isFailure)
    check(runCatching { scope.save(mapOf("mode" to "except", "identities" to ids)) }
        .exceptionOrNull() is IllegalArgumentException)

    pm.installed = original.copy(applicationInfo = replacement.copy(uid = 10125))
    check(rows().isEmpty()) { "Launcher and installed UIDs disagree" }
    pm.launcher = pm.installed.applicationInfo
    check(app()["id"] != ids[name])
    check(runCatching { scope.validate(policy) }.isFailure)
    val reinstalled = policy.copy(identities = mapOf(name to (app()["id"] as String)))
    scope.validate(reinstalled)

    pm.launcher = original.applicationInfo
    check(runCatching { scope.validate(reinstalled) }.isFailure)
    pm.installed = original.copy(signatures = original.signatures.reversed())
    scope.validate(policy)
    for (invalid in listOf(original.copy(sharedUserId = "shared"),
                           original.copy(signatures = emptyList()),
                           original.copy(applicationInfo = pm.launcher.copy(enabled = false)))) {
        pm.installed = invalid
        check(rows().isEmpty() && runCatching { scope.validate(policy) }.isFailure)
    }
    pm.installed = original
    for (owners in listOf(arrayOf(name, "other.app"), arrayOf("other.app"), null)) {
        pm.owners = owners
        check(rows().isEmpty() && runCatching { scope.validate(policy) }.isFailure)
    }
    pm.owners = arrayOf(name)
    for (uid in listOf(10124, 1000, 110123)) {
        pm.launcher = original.applicationInfo.copy(uid = uid)
        pm.installed = original.copy(applicationInfo = pm.launcher)
        check(rows().isEmpty())
    }
}
''',
}


def main():
    # Use the same offline compiler as scripts/test-android-recovery.sh.
    home = Path(os.environ.get('GRADLE_USER_HOME', Path.home() / '.gradle'))
    lib, = home.glob('wrapper/dists/gradle-9.3.1-bin/*/gradle-9.3.1/lib')
    stdlib, = lib.glob('kotlin-stdlib-[0-9]*.jar')
    with tempfile.TemporaryDirectory() as work:
        for name, body in STUBS.items():
            (Path(work) / f'{name}.kt').write_text(body, encoding='utf-8')
        subprocess.run(['java', '-cp', str(lib / '*'), 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
                        '-no-stdlib', '-no-reflect', '-cp', stdlib, '-d', work, SOURCE,
                        *Path(work).glob('*.kt')], check=True)
        subprocess.run(['java', '-cp', work + os.pathsep + str(stdlib), 'app.velum.ScopeTestKt', work],
                       check=True)
        print('PASS: AppScope')


spec = importlib.util.spec_from_file_location(
    'scope', Path(__file__).resolve().parents[1] / 'test-android-app-scope.py')
scope = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scope)


def pcap(*frames, link=1):
    header = struct.pack('<IHHIIII', 0xa1b2c3d4, 2, 4, 0, 0, 65535, link)
    return BytesIO(header + b''.join(struct.pack('<IIII', 1, 0, len(frame), len(frame)) + frame
                                     for frame in frames))


def fixture(payload=b''):
    frame = bytearray(54) + payload
    frame[12:15] = b'\x08\x00\x45'
    frame[16:18] = (40 + len(payload)).to_bytes(2, 'big')
    frame[23] = 6
    frame[30:34] = bytes([198, 51, 100, 10])
    frame[34:36] = (45000).to_bytes(2, 'big')
    frame[36:38] = (18080).to_bytes(2, 'big')
    frame[46:48] = bytes([0x50, 0x18 if payload else 2])
    return frame


def fixture6():
    frame = bytearray(74)
    frame[12:15] = b'\x86\xdd\x60'
    frame[18:22] = bytes([0, 20, 6, 64])
    frame[22:38] = bytes.fromhex('20010db8000000000000000000000001')
    frame[38:54] = bytes.fromhex('20010db8000000000000000000000010')
    frame[54:58] = struct.pack('!HH', 45001, 18080)
    frame[66:68] = bytes([0x50, 2])
    return frame


V4 = frozenset({(4, 45000)})
DUAL = V4 | {(6, 45001)}
RADIO = struct.pack('<BBHI5x', 0, 0, 13, 0x28)
QOS = b'\x88\x01' + bytes(24)
SNAP = b'\xaa\xaa\x03\0\0\0'


def wifi(payload=b''):
    header = b'\x88\x02' + bytes(24) if payload else QOS
    return RADIO + header + SNAP + fixture(payload)[12:]


class ScopeLabTest(unittest.TestCase):
    def setUp(self):
        block = patch('subprocess.Popen', side_effect=AssertionError('Offline tests only'))
        block.start()
        self.addCleanup(block.stop)

    def test_only_direct_fixture_syn_in_current_phase(self):
        syn = fixture()
        unrelated = []
        for offset, value in [(23, 17), (33, 11), (36, 0), (47, 18)]:
            other = syn.copy()
            other[offset] = value
            unrelated.append(other)
        stream = pcap(syn, fixture(b'first'), *unrelated, fixture(b'second'), syn, fixture(b'third'))
        for token, expected in [(b'first', V4), (b'second', set()), (b'third', V4)]:
            self.assertEqual(scope.read_phase(stream, token), expected)

    def test_ipv6_flow_direction_destination_and_tcp_flags(self):
        syn = fixture6()
        unrelated = []
        for offset, value in [(20, 17), (20, 58), (53, 17), (57, 0), (67, 18), (67, 4)]:
            other = syn.copy()
            other[offset] = value
            unrelated.append(other)
        stream = pcap(syn, syn, fixture(), fixture(b'one'), *unrelated, fixture(b'two'))
        self.assertEqual(scope.read_phase(stream, b'one'), DUAL)
        self.assertEqual(scope.read_phase(stream, b'two'), set())
        outbound = RADIO + QOS + SNAP + syn[12:]
        inbound = bytearray(outbound)
        inbound[14] = 2
        stream = pcap(outbound, wifi(b'one'), inbound, wifi(b'two'), link=127)
        self.assertEqual(scope.read_phase(stream, b'one'), {(6, 45001)})
        self.assertEqual(scope.read_phase(stream, b'two'), set())

    def test_bad_ipv6_cannot_hide_a_direct_syn(self):
        for offset, value in [(14, 0), (19, 21), (19, 19), (20, 0), (20, 44), (66, 0)]:
            bad = fixture6()
            bad[offset] = value
            with self.subTest(offset=offset, value=value), self.assertRaises(scope.vpn.Failure):
                scope.read_phase(pcap(bad, fixture(b'end')), b'end')

    def test_source_ports_require_complete_probe_results(self):
        parse = scope.probe.source_ports
        self.assertEqual(parse(b'v4=NO_CONNECT:45000 v6=NO_CONNECT:45001', 'deny'), (45000, 45001))
        self.assertEqual(parse(b'v4=OK:45000 v6=OK:45001', 'allow'), (45000, 45001))
        for status in (b'v4=OK v6=OK', b'v4=OK:123 v6=NO_CONNECT:456', b'v4=OK:0 v6=OK:456',
                       b'v4=OK:123 v6=OK:65536', b'v4=OK:123 v6=OK:456 garbage'):
            with self.subTest(status=status), self.assertRaises(scope.vpn.Failure):
                parse(status, 'allow')

    def test_missing_marker_and_truncation_are_not_negative_evidence(self):
        with patch.object(scope.time, 'monotonic', side_effect=[0, 1, 7]), \
                patch.object(scope.time, 'sleep'), self.assertRaisesRegex(scope.vpn.Failure, 'marker'):
            scope.read_phase(pcap(fixture(b'old')), b'new')
        stream = pcap(b'old', b'new')
        stream.getbuffer()[36:40] = struct.pack('<I', 20)
        with self.assertRaisesRegex(scope.vpn.Failure, 'truncated'):
            scope.read_phase(stream, b'new')

    def test_netsim_wifi_direct_and_control_traffic(self):
        beacon = RADIO + b'\x80' + bytes(23)
        ack = RADIO + b'\xd4' + bytes(9)
        null = RADIO + b'\xc8\x01' + bytes(24)
        arp = RADIO + QOS + SNAP + b'\x08\x06' + bytes(28)
        ipv6 = RADIO + QOS + SNAP + b'\x86\xdd\x60' + bytes(39)
        stream = pcap(wifi(), wifi(b'first'), beacon, ack, null, arp, ipv6, wifi(b'second'), link=127)
        self.assertTrue(scope.read_phase(stream, b'first'))
        self.assertFalse(scope.read_phase(stream, b'second'))

    def test_invalid_wifi_frames_cannot_hide_a_direct_syn(self):
        for end in (4, 13, 14, 25, 38, 39, 45, 46, 47, 66, 86):
            with self.subTest(end=end), self.assertRaises(scope.vpn.Failure):
                scope.read_phase(pcap(wifi()[:end], wifi(b'end'), link=127), b'end')
        # Radiotap version, length and bitmap, reserved subtype, protected,
        # four-address, fragmented, aggregated, bad SNAP, IPv4 and TCP headers.
        for offset, value in [(0, 1), (2, 12), (4, 0), (13, 0x38), (14, 0x41),
                              (14, 3), (35, 1), (37, 128), (39, 0), (47, 0), (79, 0)]:
            bad = bytearray(wifi())
            bad[offset] = value
            with self.subTest(offset=offset, value=value), self.assertRaises(scope.vpn.Failure):
                scope.read_phase(pcap(bad, wifi(b'end'), link=127), b'end')
        with self.assertRaises(scope.vpn.Failure):
            scope.read_phase(pcap(wifi(b'end'), link=105), b'end')

    def test_changed_uid_stops_before_launch(self):
        packages = b'package:app.velum uid:10120\npackage:app.velum.scopelab uid:10122'
        with patch.object(scope.vpn, 'isolation'), patch.object(scope.vpn, 'emulator'), \
                patch.object(scope.vpn, 'shell', return_value=packages) as shell, \
                self.assertRaisesRegex(scope.vpn.Failure, 'UID changed'):
            scope.probe.check('nonce', 'deny', expected_uid='10121')
        shell.assert_called_once_with('pm list packages -U app.velum')

    def test_isolation_precedes_any_guest_access(self):
        with patch.object(scope.vpn, 'isolation', side_effect=scope.vpn.Failure('unsafe')), \
                patch.object(scope.vpn, 'emulator') as emulator, self.assertRaises(scope.vpn.Failure):
            scope.run(None)
        emulator.assert_not_called()

    def scenario(self, *, extra=False, omit=False, direct=V4, shell=True, strict=False,
                 baseline=V4, initial=frozenset(), restored=frozenset()):
        server = SimpleNamespace(nonce=b'test', hits=[])
        results = []

        def probe(nonce, expect, *, expected_uid):
            self.assertEqual(expected_uid, '10121')
            self.assertEqual(nonce, 'test')
            results.append(expect)
            if expect == 'allow' and not omit:
                server.hits.extend(scope.BOTH)
            if extra and len(results) == 3:
                server.hits.append(scope.vpn.IPV4)
            return 45000, 45001

        def http(address, nonce):
            self.assertEqual(nonce, server.nonce)
            if shell:
                server.hits.append(address)

        with patch.multiple(scope.vpn, http=http, shell=lambda *a, **k: None,
                            active=lambda _: None, wait_ui=lambda *a: None, tap=lambda _: None), \
                patch.object(scope.probe, 'check', probe), patch.object(scope, 'connect'), \
                patch.object(scope, 'boundary', side_effect=[set(), baseline, initial, direct, restored]), \
                patch.object(scope, 'set_exclusion') as policy, redirect_stdout(StringIO()) as output:
            scope.exercise(server, None, '10121', require_ipv6_direct=strict)
        self.assertEqual('UNVERIFIED direct IPv6' in output.getvalue(), not strict)
        self.assertEqual(results, ['deny', 'allow', 'deny', 'allow'])
        self.assertEqual([call.args for call in policy.call_args_list],
                         [(True, '10121'), (False, '10121')])

    def test_dual_stack_evidence_required_in_each_phase(self):
        self.scenario(strict=True, baseline=DUAL, direct=DUAL)
        for key, evidence, message in [('baseline', V4, 'IPv6 SYN during baseline'),
                                       ('direct', V4, 'IPv6 SYN during excluded'),
                                       ('direct', V4 | {(6, 45002)}, 'source port'),
                                       ('initial', DUAL - V4, 'SYN during initial'),
                                       ('restored', DUAL - V4, 'SYN during restored')]:
            options = dict(strict=True, baseline=DUAL, direct=DUAL)
            options[key] = evidence
            with self.subTest(key=key, evidence=evidence), self.assertRaisesRegex(scope.vpn.Failure, message):
                self.scenario(**options)

    def test_route_controls(self):
        self.scenario()
        for case, message in [({'extra': True}, 'probe SOCKS'), ({'omit': True}, 'probe SOCKS'),
                              ({'direct': set()}, 'direct IPv4'), ({'shell': False}, 'shell SOCKS')]:
            with self.subTest(case=case), self.assertRaisesRegex(scope.vpn.Failure, message):
                self.scenario(**case)


if __name__ == '__main__':
    main()
    unittest.main()
