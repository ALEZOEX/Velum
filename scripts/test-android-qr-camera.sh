#!/usr/bin/env bash
# Compile just the preview lifecycle with the cached wrapper's Kotlin compiler.
set -euo pipefail
cd "$(dirname "$0")/../app/android"
dist=$(sed -n 's|^distributionUrl=.*/\(gradle-[0-9.]*\)-bin.zip$|\1|p' gradle/wrapper/gradle-wrapper.properties)
libs=("${GRADLE_USER_HOME:-$HOME/.gradle}"/wrapper/dists/"$dist-bin"/*/"$dist"/lib)
stdlib=("${libs[0]}"/kotlin-stdlib-[0-9]*.jar)
if [[ -z "$dist" || ! -f ${stdlib[0]} ]]; then
    echo "Missing cached Gradle wrapper with Kotlin compiler ($dist)" >&2
    exit 1
fi
out=$(mktemp -d)
trap 'rm -rf -- "$out"' EXIT
java -cp "${libs[0]}/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
    -no-stdlib -no-reflect -cp "${stdlib[0]}" -d "$out" \
    app/src/main/kotlin/app/velum/QrCameraScan.kt \
    app/src/test/kotlin/app/velum/QrCameraScanTest.kt
java -cp "$out:${stdlib[0]}" app.velum.QrCameraScanTestKt
echo "PASS: QrCameraScan"
