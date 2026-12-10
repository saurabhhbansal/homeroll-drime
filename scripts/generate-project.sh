#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

version=2.49.1
checksum=85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b
tool="$PWD/.build-tools/xcodegen-$version"
if [[ ! -x "$tool/bin/xcodegen" ]]; then
  mkdir -p "$tool"
  curl --fail --silent --show-error --location --retry 3 \
    "https://github.com/yonaskolb/XcodeGen/releases/download/$version/xcodegen.zip" -o "$tool/download.zip"
  printf '%s  %s\n' "$checksum" "$tool/download.zip" | shasum -a 256 -c
  unzip -q -o "$tool/download.zip" -d "$tool"
  if [[ -d "$tool/xcodegen" ]]; then
    mv "$tool/xcodegen/"* "$tool/"
    rmdir "$tool/xcodegen"
  fi
  rm "$tool/download.zip"
fi
"$tool/bin/xcodegen" generate --spec project.yml
