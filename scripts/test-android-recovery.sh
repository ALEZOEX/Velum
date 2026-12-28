#!/usr/bin/env bash
# Use the Kotlin compiler already provided by the project's Gradle wrapper.
set -euo pipefail
cd "$(dirname "$0")/../app/android"
gradle=("${GRADLE_USER_HOME:-$HOME/.gradle}"/wrapper/dists/gradle-9.3.1-bin/*/gradle-9.3.1/lib)
[[ ${#gradle[@]} == 1 && -d ${gradle[0]} ]]
lib=${gradle[0]}
stdlib=("$lib"/kotlin-stdlib-[0-9]*.jar)
[[ -f ${stdlib[0]} ]]
out=$(mktemp -d)
trap 'rm -rf -- "$out"' EXIT
java -cp "$lib/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
    -no-stdlib -no-reflect -cp "${stdlib[0]}" -d "$out" \
    app/src/main/kotlin/app/velum/{SessionTraffic,Recovery,WireGuardImport,GeoImport,ProfileImport,EndpointPing,ProxyCheck,UpdatePolicy}.kt \
    app/src/test/kotlin/app/velum/{SessionTraffic,Recovery,NotificationStop,SessionStorage,RejectedSessionRestore,WireGuardImport,GeoImport,ProfileImport,EndpointPing,ProxyCheck,UpdatePolicy}Test.kt
for test in SessionTraffic Recovery NotificationStop SessionStorage RejectedSessionRestore WireGuardImport GeoImport ProfileImport EndpointPing ProxyCheck UpdatePolicy; do
    java -cp "$out:${stdlib[0]}" "app.velum.${test}TestKt"
    echo "PASS: $test"
done
