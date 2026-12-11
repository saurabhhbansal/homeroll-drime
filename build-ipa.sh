#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin ]] || ! command -v xcodebuild >/dev/null; then
  echo "A macOS host with full Xcode and the iOS SDK is required." >&2
  exit 1
fi
xcodebuild -version
xcodebuild -showsdks
scripts/generate-project.sh
output="$PWD/artifacts"
mkdir -p "$output"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
build_number="${GITHUB_RUN_NUMBER:-1}"
xcodebuild -project CloudRoll.xcodeproj -scheme CloudRoll -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$stage/derived" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CURRENT_PROJECT_VERSION="$build_number" \
  build | tee "$output/device-build.log"
app="$stage/derived/Build/Products/Release-iphoneos/CloudRoll.app"
identifier="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Info.plist")"
minimum="$(/usr/libexec/PlistBuddy -c 'Print MinimumOSVersion' "$app/Info.plist")"
test "$identifier" = net.cloudroll.photos
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleSupportedPlatforms:0' "$app/Info.plist")" = iPhoneOS
test -x "$app/CloudRoll"
xcrun lipo "$app/CloudRoll" -verify_arch arm64
for extension in FotosShare FotosWidget; do
  plugin="$app/PlugIns/$extension.appex"
  executable="$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$plugin/Info.plist")"
  test -x "$plugin/$executable"
  xcrun lipo "$plugin/$executable" -verify_arch arm64
done
mkdir "$stage/Payload"
ditto "$app" "$stage/Payload/CloudRoll.app"
archive="CloudRoll-$version-$build_number-unsigned.ipa"
(
  cd "$stage"
  zip -q -r "$archive" Payload
  unzip -tq "$archive"
)
mv -f "$stage/$archive" "$output/$archive"
(
  cd "$output"
  shasum -a 256 "$archive" > "$archive.sha256"
  shasum -a 256 -c "$archive.sha256"
)
cat > "$output/BUILD.txt" <<METADATA
Source: $(git rev-parse HEAD)
App: $identifier
Version: $version ($build_number)
Minimum iOS: $minimum
Signing: unsigned, signing required for installation
Artifact: $archive
$(cat "$output/$archive.sha256")
METADATA
