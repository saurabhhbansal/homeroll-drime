#!/usr/bin/env bash
# Makes everything that is generated and not in the repository. Needs Flutter, Node, Java 21 and Rust (versions: mise.toml).
#   scripts/codegen.sh          everything (about 7 minutes)
#   scripts/codegen.sh quick    texts and Dart code only
set -euo pipefail
cd "$(dirname "$0")/.."
step() { echo "== $1"; }

if [ "${1:-}" != quick ]; then
  step "API client"
  (cd open-api && npm ci --silent >/dev/null 2>&1 || true; bash bin/generate-dart-sdk.sh >/dev/null)
fi
cd mobile
step "packages"
flutter pub get --enforce-lockfile >/dev/null
node ./scripts/build_runner_patch.mjs
step "texts"
dart run easy_localization:generate -S ../i18n >/dev/null
dart run bin/generate_keys.dart >/dev/null
if [ "${1:-}" != quick ]; then
  step "platform channels"
  for file in pigeon/*.dart; do dart run pigeon --input "$file" >/dev/null; done
fi
step "Dart code"
dart run drift_dev make-migrations >/dev/null
dart run build_runner build | tail -1
dart run drift_dev schema generate --data-classes --companions drift_schemas/main/ test/drift/main/generated/ >/dev/null
if [ "${1:-}" != quick ]; then
  step "native core"
  cd ../native/native_core
  cargo check -q -p native_core_ffi
  flutter pub get >/dev/null
  dart run ffigen --config ffigen.yaml >/dev/null
fi
echo "done"
