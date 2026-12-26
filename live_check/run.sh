#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/lib/drime" "$work/bin"
cp "$here"/../mobile/lib/drime/drime_{api,library,oauth,records,server,server_library}.dart "$work/lib/drime/"
cp "$here/main.dart" "$work/bin/"
cat > "$work/pubspec.yaml" <<'Y'
name: immich_mobile
publish_to: none
environment:
  sdk: ^3.12.0
dependencies:
  crypto: ^3.0.6
Y
cd "$work"
dart pub get >/dev/null
dart run bin/main.dart
