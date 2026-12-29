#!/usr/bin/env bash
# Use the Kotlin compiler already provided by the project's Gradle wrapper.
set -euo pipefail
cd "$(dirname "$0")/../app/android"
gradle=("${GRADLE_USER_HOME:-$HOME/.gradle}"/wrapper/dists/gradle-9.3.1-bin/*/gradle-9.3.1/lib)
[[ ${#gradle[@]} == 1 && -d ${gradle[0]} ]]
lib=${gradle[0]}
stdlib=("$lib"/kotlin-stdlib-[0-9]*.jar)
[[ -f ${stdlib[0]} ]]
gson=("$lib"/gson-[0-9]*.jar)
[[ -f ${gson[0]} ]]
classpath="${stdlib[0]}:${gson[0]}"
sources=()
case ${1:-} in
    --android-sdk)
        android_jar=${ANDROID_HOME:?}/platforms/android-36/android.jar
        [[ -r $android_jar ]] || { echo "Android SDK 36 required" >&2; exit 1; }
        classpath+=":$android_jar"
        sources+=(app/src/main/kotlin/app/velum/LastSession.kt)
        ;;
    '') ;;
    *) echo "Usage: $0 [--android-sdk]" >&2; exit 2 ;;
esac
out=$(mktemp -d)
trap 'rm -rf -- "$out"' EXIT
# Use Gradle's bundled streaming JSON implementation for the host JVM.
# Android production uses the SDK's android.util reader and writer only.
cat > "$out/JsonStreams.kt" <<'EOF'
package android.util
typealias JsonReader = com.google.gson.stream.JsonReader
typealias JsonWriter = com.google.gson.stream.JsonWriter
typealias JsonToken = com.google.gson.stream.JsonToken
EOF
sources+=("$out/JsonStreams.kt")
java -cp "$lib/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
    -no-stdlib -no-reflect -cp "$classpath" -d "$out" "${sources[@]}" \
    app/src/main/kotlin/app/velum/{SessionTraffic,SubscriptionScope,Recovery,WireGuardImport,GeoImport,ProfileImport,EndpointPing,ProxyCheck,UpdatePolicy}.kt \
    app/src/test/kotlin/app/velum/{SessionTraffic,SubscriptionScope,Recovery,NotificationStop,SessionStorage,RejectedSessionRestore,WireGuardImport,GeoImport,ProfileImport,EndpointPing,ProxyCheck,UpdatePolicy}Test.kt
for test in SessionTraffic SubscriptionScope Recovery NotificationStop SessionStorage RejectedSessionRestore WireGuardImport GeoImport ProfileImport EndpointPing ProxyCheck UpdatePolicy; do
    java -cp "$out:${stdlib[0]}:${gson[0]}" "app.velum.${test}TestKt"
    echo "PASS: $test"
done
