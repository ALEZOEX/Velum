#!/usr/bin/env bash
# No fallback to a local ADB server or to a physical device.
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   ${RUNNER_OS:-} == Linux && ${RUNNER_ARCH:-} == X64 &&
   ${GITHUB_EVENT_NAME:-} == workflow_dispatch && ${GITHUB_REPOSITORY:-} == ALEZOEX/Velum &&
   $EUID -ne 0 ]] || {
    echo 'Requires the hosted, non-root Velum Android job.' >&2
    exit 2
}
[[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]] || {
    echo 'Hosted runner lost read/write access to the KVM device before guest startup.' >&2
    exit 2
}
if compgen -e | grep -E '^(ADB|ANDROID_(SERIAL|ADB))' >/dev/null; then
    echo 'Refusing ADB environment overrides.' >&2
    exit 2
fi
cd "${GITHUB_WORKSPACE:?}"
scenario=${VELUM_AVD_SCENARIO:-wireguard}
if [[ "$scenario" == signed-* ]]; then
    test -s "$RUNNER_TEMP/upgrade/previous.apk"
    test -s "$RUNNER_TEMP/upgrade/candidate.apk"
    grep -Eq '^[1-9][0-9]{0,2}$' "$RUNNER_TEMP/upgrade/preview"
    test -x "$ANDROID_HOME/build-tools/36.0.0/apksigner"
else
    (cd dist && sha256sum --strict -c velum-android-debug.apk.sha256)
fi
lab=$(mktemp -d "${RUNNER_TEMP:?}/velum-avd.XXXXXXXX")
mkdir "$lab/home" "$lab/run"
test -x "$ANDROID_HOME/emulator/emulator"
test -x "$ANDROID_HOME/platform-tools/adb"
case "$scenario" in
    wireguard|vision|signed-wireguard) test -x bin/sing-box ;;
    xhttp) test -x bin/sing-box; test -x bin/xray ;;
    scope|signed-app-modes|signed-subscription-apps) test -x "${JAVA_HOME:?}/bin/javac" ;;
    signed-upgrade|signed-expanded|signed-lockdown|signed-revoke|signed-installer) ;;
    signed-geo) test -s "$RUNNER_TEMP/geo-export/velum-geo-bundle.json" ;;
    signed-xhttp) test -x bin/sing-box; test -x bin/xray ;;
    subscription-retry|subscription-card|subscription-home|subscription-batch|subscription-management|subscription-live|subscription-geo|subscription-geo-auto)
        test -f "$RUNNER_TEMP/subscription-lab.apk"
        if [[ "$scenario" == subscription-live ]]; then
            test -x bin/sing-box; test -x bin/xray
        fi
        ;;
    *) echo 'Unknown offline Android scenario' >&2; exit 2 ;;
esac
test -f "$RUNNER_TEMP/avd-$scenario/VelumLab.ini"
# The PID namespace owns the emulator, ADB, and peers. If its init exits,
# the kernel destroys all remaining tasks in this namespace.
timeout --kill-after=15s 18m unshare --user --map-root-user --mount --net --pid \
    --fork --mount-proc --kill-child=KILL env -i \
    GITHUB_ACTIONS="$GITHUB_ACTIONS" RUNNER_ENVIRONMENT="$RUNNER_ENVIRONMENT" \
    GITHUB_REPOSITORY="$GITHUB_REPOSITORY" GITHUB_EVENT_NAME="$GITHUB_EVENT_NAME" \
    RUNNER_OS="$RUNNER_OS" RUNNER_ARCH="$RUNNER_ARCH" \
    LAB="$lab" SCENARIO="$scenario" HOME="$lab/home" TMPDIR="$lab" XDG_RUNTIME_DIR="$lab/run" \
    LANG=C.UTF-8 JAVA_HOME="${JAVA_HOME:-}" ANDROID_HOME="$ANDROID_HOME" ANDROID_SDK_ROOT="$ANDROID_HOME" \
    ANDROID_AVD_HOME="$RUNNER_TEMP/avd-$scenario" ANDROID_EMULATOR_HOME="$lab/home" \
    SUBSCRIPTION_APK="$RUNNER_TEMP/subscription-lab.apk" \
    UPGRADE_DIR="$RUNNER_TEMP/upgrade" \
    GEO_BUNDLE="$RUNNER_TEMP/geo-export/velum-geo-bundle.json" \
    ANDROID_USER_HOME="$lab/home" LP_NUM_THREADS=2 \
    HOST_NET="$(readlink /proc/self/ns/net)" HOST_MNT="$(readlink /proc/self/ns/mnt)" \
    PATH="$ANDROID_HOME/platform-tools:/usr/bin:/bin:/usr/sbin:/sbin" bash -seu <<'NAMESPACE'
{
set -o pipefail
test "$$" = 1
test "$HOST_NET" != "$(readlink /proc/self/ns/net)"
test "$HOST_MNT" != "$(readlink /proc/self/ns/mnt)"
test "$(ip -o link show | wc -l)" = 1
mount --make-rprivate /
if [[ -d /dev/bus/usb ]]; then
    mount -t tmpfs -o size=32k tmpfs /dev/bus/usb
    test -z "$(ls -A /dev/bus/usb)"
fi
mount -t tmpfs -o size=32m,mode=0700 tmpfs /run
ip link set lo up
ip -6 addr add 2001:db8:aaaa::1/128 dev lo
if [[ "$SCENARIO" == signed-app-modes || "$SCENARIO" == signed-subscription-apps ]]; then
    # After host namespace checks and before spawning the emulator. No default
    # route. The two HTTP responders exist only during the positive controls.
    ip -4 addr add 198.51.100.10/32 dev lo
    ip -6 addr add 2001:db8::10/128 dev lo
fi
# The emulator modem connects to ::1 with AI_ADDRCONFIG. Check this
# before booting the AVD and keep the only interface in the lab as lo.
python3 -IB -c 'import socket as s; assert s.getaddrinfo("::1", 0, s.AF_INET6, s.SOCK_STREAM, 0, s.AI_ADDRCONFIG)'
python3 -IB -c 'import runpy; runpy.run_path("scripts/test-android-wireguard-peer.py")["isolation"]()'
if [[ "$SCENARIO" == subscription-* || "$SCENARIO" == signed-* ]]; then
    # Match the tested software-rendered Flutter lab. The display, its
    # sockets, and the renderer live only in this offline PID/mount namespace.
    mount -t tmpfs -o size=128m,mode=1777 tmpfs /tmp
    export DISPLAY=:77 LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe EGL_PLATFORM=x11
    Xvfb "$DISPLAY" -screen 0 1280x1440x24 -nolisten tcp -noreset >"$LAB/xvfb.log" 2>&1 &
    display_pid=$!
    for ((attempt=0;attempt<80;attempt++)); do
        kill -0 "$display_pid"
        [[ -S /tmp/.X11-unix/X77 ]] && break
        sleep .1
    done
    glxinfo -B >"$LAB/glx.log" 2>&1
    grep 'OpenGL renderer string: llvmpipe' "$LAB/glx.log"
    graphics=(-gpu host)
    if [[ "$SCENARIO" == signed-app-modes || "$SCENARIO" == signed-subscription-apps ]]; then
        # A separate, non-privileged Android UID. This fixture is never
        # part of a candidate APK, artifact upload or signing operation.
        python3 -IB scripts/tests/android-scope-lab/build.py --output "$LAB/scope-lab.apk"
        graphics+=(-netsim-args "--pcap")
    fi
    if [[ "$SCENARIO" == signed-expanded ]]; then
        # The fresh guest can share only this namespace's empty Xvfb clipboard.
        # The permission-denial probe must never open a host camera.
        graphics+=(-camera-back emulated -camera-front none)
    fi
    if [[ "$SCENARIO" == subscription-geo || "$SCENARIO" == subscription-geo-auto ]]; then
        # A local route, never an additional interface address. The isolation
        # check still requires the original, exact set of loopback addresses.
        ip -4 route add local 198.51.100.27/32 dev lo
        graphics+=(-dns-server 127.0.0.1)
    elif [[ "$SCENARIO" == signed-geo ]]; then
        # A controlled direct sink. No external link exists in this namespace.
        ip -4 route add local 2.16.21.17/32 dev lo table local
    fi
elif [[ "$SCENARIO" == scope ]]; then
    # The scope runner owns port 19080 so it can observe each SOCKS request.
    python3 -IB scripts/tests/android-scope-lab/build.py --output "$LAB/scope-lab.apk"
    graphics=(-gpu swiftshader -netsim-args "--pcap")
else
    python3 -IB scripts/test-android-peer.py --nonce velum-android-test >"$LAB/peer.log" 2>&1 &
    peer=$!
    graphics=(-gpu swiftshader_indirect)
fi
adb start-server >"$LAB/start-adb.log" 2>&1
device() { timeout 45 adb -s emulator-5560 "$@"; }
finish() {
    local rc=$?
    set +e
    if (( rc != 0 )) && kill -0 "$engine" 2>/dev/null; then
        # Report only a fixed category, never an arbitrary window title.
        device shell dumpsys window 2>/dev/null | awk '
            /mCurrentFocus=/ {
                category = "other"
                if (/Application Not Responding/) category = "ANR"
                else if (/Application Error/) category = "crash"
                else if (/app\.velum/) category = "Velum"
                else if (/com\.android\.systemui/) category = "system-ui"
                else if (/com\.android\.launcher/) category = "launcher"
                else if (/com\.android\.documentsui/) category = "picker"
                else if (/com\.android\.settings/) category = "settings"
                print "OBSERVED foreground", category
            }
            /mShowingLockscreen=true|isStatusBarKeyguard=true/ {locked = 1}
            END {print "OBSERVED lock screen marker", locked ? "present" : "not seen"}
        '
    fi
    if grep -aq 'Unable to connect character device modem' "$LAB/emu.log"; then
        echo 'OBSERVED emulator modem character device failure'
    fi
    timeout 6 adb -s emulator-5560 emu kill >/dev/null 2>&1
    timeout 6 adb kill-server >/dev/null 2>&1
}
trap finish EXIT
"$ANDROID_HOME/emulator/emulator" -avd VelumLab -accel on -port 5560 \
    -no-window -no-snapshot -no-boot-anim -no-audio -no-metrics \
    "${graphics[@]}" -feature -Vulkan -cores 2 -memory 2048 >"$LAB/emu.log" 2>&1 &
engine=$!
boot() {
    local limit=$((SECONDS + 210))
    until [[ $(device shell getprop sys.boot_completed 2>/dev/null | tr -d '\r') == 1 ]]; do
        if ! kill -0 "$engine" || ((SECONDS > limit)) ||
            { [[ -n ${peer:-} ]] && ! kill -0 "$peer"; }; then
            echo 'Emulator boot failed or a fixture exited.'
            grep -aE '^ERROR|^FATAL' "$LAB/emu.log" | cut -c1-160 | tail -6 || true
            return 1
        fi
        sleep 1
    done
    python3 -IB -c 'import runpy; lab=runpy.run_path("scripts/test-android-vpn.py"); lab["isolation"](); lab["emulator"]()'
    test "$(device shell getprop ro.build.version.sdk | tr -d '\r')" = 34
    device shell input keyevent KEYCODE_WAKEUP
    device shell wm dismiss-keyguard
}
boot
echo 'Ready: fresh offline AOSP API 34'
run_xhttp_probe() {
    python3 -uIB scripts/test-android-xhttp.py --profiles "$LAB/transport.json" \
        --observe-sni --observe-routes >"$LAB/transport.log" 2>&1 &
    local transport=$! limit=$((SECONDS + 60))
    until test -s "$LAB/transport.json" && grep -q '^READY ' "$LAB/transport.log"; do
        kill -0 "$transport"
        (( SECONDS < limit )) || { echo 'XHTTP peer unavailable'; exit 1; }
        sleep 1
    done
    python3 -uIB "$@" --hosted --ndk "$ANDROID_HOME/ndk/28.2.13676358" --xhttp "$LAB/transport.json"
    kill -TERM "$transport"
    wait "$transport"
}
scope_capture() {
    # Only the fresh guest's simulated Wi-Fi capture may be used.
    pcap="$LAB/android/netsimd/pcaps/netsim-0-VelumLab-WIFI.pcap"
    [[ -f "$pcap" && -s "$pcap" && ! -L "$pcap" ]] || {
        echo 'Missing live VelumLab Wi-Fi capture' >&2
        exit 1
    }
}
if [[ "$SCENARIO" == signed-* ]]; then
    device shell settings put system screen_off_timeout 1200000
    args=(--preview "$(cat "$UPGRADE_DIR/preview")" --previous "$UPGRADE_DIR/previous.apk"
          --apk "$UPGRADE_DIR/candidate.apk")
    case "$SCENARIO" in
        signed-app-modes|signed-subscription-apps)
            scope_capture
            python3 -uIB "scripts/test-android-$SCENARIO.py" --disposable --official --hosted "${args[@]}" \
                --scope-apk "$LAB/scope-lab.apk" --pcap "$pcap" --direct-transfer
            ;;
        signed-upgrade)
            python3 -uIB scripts/test-android-signed-refresh.py --disposable --migration --official "${args[@]}"
            ;;
        signed-expanded)
            python3 -uIB scripts/test-android-signed-expanded.py --disposable --official --hosted "${args[@]}"
            ;;
        signed-xhttp)
            python3 -uIB -c 'import runpy; runpy.run_path("scripts/test-android-prepare-ci.py")["prepare_hosted_handoff"]()'
            run_xhttp_probe scripts/test-android-signed-xhttp.py --disposable --official --handoff "${args[@]}"
            ;;
        signed-wireguard)
            python3 -uIB -c 'import runpy; runpy.run_path("scripts/test-android-prepare-ci.py")["prepare_hosted_handoff"]()'
            python3 -uIB scripts/test-android-signed-wireguard.py --disposable --official --hosted "${args[@]}" \
                --ndk "$ANDROID_HOME/ndk/28.2.13676358" --core "$PWD/bin/sing-box" --outage --require-first-http4
            ;;
        signed-installer)
            python3 -uIB scripts/test-android-package-installer.py --disposable --official --hosted "${args[@]}"
            ;;
        signed-revoke)
            python3 -uIB scripts/test-android-signed-revoke.py --disposable --official --hosted "${args[@]}"
            ;;
        signed-geo)
            python3 -uIB scripts/test-android-signed-geo-traffic.py --disposable --official --hosted "${args[@]}" \
                --ndk "$ANDROID_HOME/ndk/28.2.13676358" --catalog .velum-geo-source/geo --bundle "$GEO_BUNDLE"
            ;;
        signed-lockdown)
            python3 -uIB scripts/test-android-signed-recovery.py --disposable --official --hosted "${args[@]}" \
                --sigkill --ndk "$ANDROID_HOME/ndk/28.2.13676358" --policy lockdown --interval 65
            ;;
        *) exit 2 ;;
    esac
    kill -0 "$engine"
    exit 0
fi
if [[ "$SCENARIO" == subscription-* ]]; then
    device shell settings put system screen_off_timeout 1200000
    python3 -uIB -c '
import runpy, time
prep = runpy.run_path("scripts/test-android-prepare-ci.py")
deadline = time.monotonic() + 90
while "WIFI" not in prep["guard"]():
    if time.monotonic() >= deadline:
        raise SystemExit("No Wi-Fi in the fresh AVD")
    time.sleep(1)'
    args=(--disposable --apk "$SUBSCRIPTION_APK")
    case "$SCENARIO" in
        subscription-retry|subscription-card)
            if [[ "$SCENARIO" == subscription-card ]]; then args+=(--after-notice); fi
            python3 -uIB scripts/test-android-subscription-retry.py "${args[@]}"
            ;;
        subscription-home)
            python3 -uIB scripts/test-android-home-actions.py "${args[@]}"
            ;;
        subscription-batch)
            python3 -uIB scripts/test-android-subscription-batch.py "${args[@]}"
            ;;
        subscription-management)
            python3 -uIB scripts/test-android-provider-management.py "${args[@]}"
            ;;
        subscription-geo)
            python3 -uIB scripts/test-android-geo-retry.py "${args[@]}" --hosted \
                --catalog .velum-geo-source/geo
            ;;
        subscription-geo-auto)
            python3 -uIB scripts/test-android-geo-auto.py "${args[@]}" --hosted \
                --catalog .velum-geo-source/geo
            ;;
        subscription-live)
            run_xhttp_probe scripts/test-android-expanded-live.py "${args[@]}"
            ;;
        *) exit 2 ;;
    esac
    kill -0 "$engine"
    exit 0
fi
if [[ "$SCENARIO" == scope ]]; then
    scope_capture
    for setting in window_animation_scale transition_animation_scale animator_duration_scale; do
        device shell settings put global "$setting" 0
    done
    device install -t "$LAB/scope-lab.apk" | grep -Fx Success
    python3 -uIB scripts/test-android-app-scope.py --disposable --pcap "$pcap" \
        --apk dist/velum-android-debug.apk
    kill -0 "$engine"
    exit 0
fi
if [[ "$SCENARIO" != wireguard ]]; then
    # Each transport gets a clean guest. The standard APK never receives a
    # lab CA. Only the ephemeral peer sees its generated private keys.
    case "$SCENARIO" in
        xhttp) fixture=scripts/test-android-xhttp.py; option=--xhttp ;;
        vision) fixture=scripts/test-android-transports.py; option=--transports ;;
        *) exit 2 ;;
    esac
    # Exercise the same post-boot modem sequence as WireGuard before
    # starting additional transport peers or their CPU-intensive self-tests.
    python3 -uIB -c 'import runpy; runpy.run_path("scripts/test-android-prepare-ci.py")["prepare_uplinks"]()'
    python3 -uIB "$fixture" --self-test
    python3 -uIB "$fixture" --profiles "$LAB/transport.json" &
    transport=$!
    limit=$((SECONDS + 45))
    until test -s "$LAB/transport.json"; do
        if ! kill -0 "$transport" || ! kill -0 "$peer" || ! kill -0 "$engine" || ((SECONDS > limit)); then
            echo 'Transport fixture did not publish its profile' >&2
            exit 1
        fi
        sleep 1
    done
    python3 -uIB scripts/test-android-vpn.py --disposable --apk dist/velum-android-debug.apk \
        "$option" "$LAB/transport.json" --cellular-cycle
    # Bash succeeds for a list of PIDs if any one of them is alive.
    for pid in "$transport" "$peer" "$engine"; do kill -0 "$pid"; done
    kill -TERM "$transport"
    wait "$transport"
    exit 0
fi
python3 -uIB scripts/test-android-prepare-ci.py --apk dist/velum-android-debug.apk
old_boot=$(device shell cat /proc/sys/kernel/random/boot_id | tr -d '\r')
[[ $old_boot =~ ^[0-9a-f-]{36}$ ]]
device reboot
limit=$((SECONDS + 160))
while :; do
    new_boot=$(device shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r' || true)
    if [[ $new_boot =~ ^[0-9a-f-]{36}$ && $new_boot != "$old_boot" ]]; then break; fi
    ((SECONDS < limit)) || { echo 'Missing distinct boot ID'; exit 1; }
    sleep 1
done
boot
python3 -uIB scripts/test-android-lockdown.py after-reboot
echo 'PASS new boot ID and post-reboot HTTP4/6 before opening the app'
# The reboot assertion runs independently of the foreground activity.
# Return to the home screen of this blank AVD before the first UI tap.
device shell input keyevent KEYCODE_WAKEUP
device shell wm dismiss-keyguard
device shell input keyevent KEYCODE_HOME
python3 -uIB scripts/test-android-wireguard.py --core bin/sing-box \
    --ndk "$ANDROID_HOME/ndk/28.2.13676358" --hspa-handover --outage --crash --force-stop
python3 -uIB scripts/test-android-lockdown.py revoke
} </dev/null
NAMESPACE
