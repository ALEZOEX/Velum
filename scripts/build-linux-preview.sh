#!/usr/bin/env bash
# Build the same opt-in preview in all Linux containers. No tag or upload.
set -euo pipefail
cd "$(dirname "$0")/../app"
base=0.1.0-alpha.6
# Keep quick-start links pinned to the last public, multi-distro bundle.
# Local and CI candidates may advance independently before publication.
published=5
number=6
if ((number < published)); then
  echo 'Linux candidate predates the public preview.' >&2
  exit 1
fi
version=$(sed -nE 's/^version: ([^+ ]+)\+[1-9][0-9]*$/\1/p' pubspec.yaml)
if [[ "$version" != "$base" ]]; then
  echo 'Register a new Linux preview for this app version.' >&2
  exit 1
fi
flutter pub get
flutter build linux --release --no-pub --dart-define="VELUM_LINUX_PREVIEW=$number"
LC_ALL=C grep -aFq -- "$base-preview.$number" build/linux/x64/release/bundle/lib/libapp.so
echo "Linux preview $base-preview.$number"
